// SPDX-License-Identifier: LGPL-3.0-only
/* solhint-disable one-contract-per-file */
pragma solidity 0.8.24;

import { BaseTransactionGuard } from "./BaseTransactionGuard.sol";
import { ISafe } from "./interfaces/ISafe.sol";
import { IOwnerManager } from "./interfaces/IOwnerManager.sol";
import { IGuardManager } from "./interfaces/IGuardManager.sol";
import { IModuleManager } from "./interfaces/IModuleManager.sol";
import { IFallbackManager } from "./interfaces/IFallbackManager.sol";
import { Enum } from "./libraries/Enum.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

interface ITokenOps {
  function transfer(address to, uint256 amount) external;
  function approve(address spender, uint256 amount) external;
  function increaseAllowance(address spender, uint256 amount) external;
  function transferFrom(address from, address to, uint256 amount) external;
  function allowance(address owner, address spender) external view returns (uint256);
}

/// @dev Selectors that can never be allowlisted as Routine / Pause: they always stay Critical.
interface IDenied {
  function upgradeTo(address impl) external;
  function upgradeToAndCall(address impl, bytes calldata data) external;
  function upgrade(address proxy, address impl) external;
  function upgradeAndCall(address proxy, address impl, bytes calldata data) external;
  function grantRole(bytes32 role, address account) external;
  function revokeRole(bytes32 role, address account) external;
  function renounceRole(bytes32 role, address account) external;
  function beginDefaultAdminTransfer(address admin) external;
  function transferOwnership(address owner) external;
  function renounceOwnership() external;
  function setOwner(address owner) external;
  function changeAdmin(address admin) external;
  function changeProxyAdmin(address proxy, address admin) external;
  function setPendingAdmin(address admin) external;
  function _setPendingAdmin(address admin) external;
  function unpause() external;
}

interface IMultiSend {
  function multiSend(bytes memory transactions) external;
}

/// @dev StorageAccessible, part of Safe 1.3.0 and 1.4.1
interface IStorageAccessible {
  function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);
}

/**
 * @title SafeGuard v2 - tiered auditor approvals, timelock, recipient allowlist and transfer caps.
 * @author Lista
 * @notice Every Safe tx (or MultiSendCallOnly batch, taking its strictest inner op) falls in one tier:
 *  - Rejection (to = Safe, everything else zero) and Pause (allowlisted pause calls): no auditor.
 *  - Routine: allowlisted calls whose recipient params are the Safe or allowlisted and whose amount params fit
 *    the daily token cap, transfers within the daily cap to allowlisted recipients, approvals within a listed
 *    spender's allowance cap: 1 auditor, no delay.
 *  - Critical: everything not classified, over-cap amounts, non-allowlisted recipients or spenders, owner
 *    removal / swap, raising the threshold: 1 auditor + 24h, or 2 auditors with no delay when every recipient
 *    and spender is allowlisted (emergency; never for swapOwner).
 *  - Config: Safe settings (guard, modules, fallback handler, adding owners, lowering threshold) and any change
 *    to this guard's lists: 2 auditors + 24h from the second approval, no bypass.
 * After execution the guard checks that a tx without a Safe self-call left the owners, threshold, modules, guard,
 * fallback handler and singleton unchanged, and that a Routine tx left every approved allowance within its cap.
 * Amounts count against the daily caps (refilling continuously over 24h) only when the tx succeeded.
 * Owners alone (no executor, no auditor) can replace an auditor or change the guard after a 7-day escape delay,
 * within the 7 days after that; only the Safe can cancel it. Gas refunds and delegatecalls other than to the
 * constructor-fixed targets are always blocked.
 */
contract SafeGuard is BaseTransactionGuard {
  using EnumerableSet for EnumerableSet.AddressSet;

  /* ============ Constants ============ */
  // tiers, ordered by strictness
  uint8 public constant PAUSE = 1;
  uint8 public constant ROUTINE = 2;
  uint8 public constant CRITICAL = 3;
  uint8 public constant CONFIG = 4;

  // where an amount param's cap token comes from
  uint8 public constant AMT_NONE = 0; // no amount param
  uint8 public constant AMT_FIXED = 1; // Amount.token
  uint8 public constant AMT_WORD = 2; // the address in head word Amount.tokenWord
  uint8 public constant AMT_TARGET = 3; // the called contract (vault shares, OFT tokens)
  uint8 public constant AMT_ZERO = 4; // no token: the amount must be 0, any other value is over cap

  // Rule.flags: native value sent with the call counts against the native cap without the target being a recipient
  // (e.g. a LayerZero messaging fee)
  uint8 public constant RULE_VALUE = 1;

  uint256 public constant DELAY = 24 hours;
  // approvals of a hash are usable until its first (still valid) approval + HASH_TTL
  uint256 public constant HASH_TTL = 7 days;
  uint256 public constant ESCAPE_DELAY = 7 days;
  // a matured escape stays usable for ESCAPE_WINDOW, then it has to be proposed again
  uint256 public constant ESCAPE_WINDOW = 7 days;
  // auditors needed for Config / emergency
  uint256 public constant MIN_AUDITORS = 2;
  bytes32 private constant SAFE_TX_TYPEHASH = 0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8;

  address private constant SENTINEL = address(0x1);
  // keccak256("guard_manager.guard.address") / keccak256("fallback_manager.handler.address")
  bytes32 private constant GUARD_SLOT = 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
  bytes32 private constant FALLBACK_HANDLER_SLOT = 0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;

  // transient storage, per Safe, from checkTransaction to checkAfterExecution
  uint256 private constant T_ACTIVE = 1; // a classified tx is running
  uint256 private constant T_SNAPSHOT = 2; // hash of the Safe settings before it (0: the tx calls the Safe)
  uint256 private constant T_PENDING = 3; // token => amount counted by it
  uint256 private constant T_TOKENS = 4; // 0 => count, i + 1 => token with a pending amount
  uint256 private constant T_ALLOWANCES = 5; // 0 => count, 2i + 1 => token, 2i + 2 => spender to check
  uint256 private constant T_SKIP = 6; // settings the tx's own Safe self-calls may change (F_*)

  // Safe settings compared after execution
  uint8 private constant F_OWNERS = 1; // owners and threshold
  uint8 private constant F_MODULES = 2;
  uint8 private constant F_GUARD = 4;
  uint8 private constant F_FALLBACK = 8;
  uint8 private constant F_SINGLETON = 16;
  uint8 private constant F_ALL = 31;

  /* ============ Types ============ */
  /// @dev Two approval slots; a slot counts only while its holder is still an auditor of the Safe.
  struct Approval {
    address a1;
    uint64 t1;
    address a2;
    uint64 t2;
  }

  /// @dev An amount param: head word `word`, or with inner = k > 0, word k - 1 of the dynamic param that head
  /// word `word` points to (e.g. amountLD inside LayerZero's SendParam).
  struct Amount {
    uint8 mode; // AMT_*
    uint8 word;
    uint8 inner;
    uint8 tokenWord; // AMT_WORD
    address token; // AMT_FIXED (address(0) = native)
  }

  struct Usage {
    uint256 amount;
    uint256 at; // when amount was last updated
  }

  struct Rule {
    uint8 tier; // PAUSE or ROUTINE
    uint64 recipientWords; // bit i set: head word i is an address that must be the Safe or allowlisted
    uint8 recipientWord; // with recipientInner = k > 0, word k - 1 of the dynamic param at head word
    uint8 recipientInner; //   recipientWord must be the Safe or allowlisted too (e.g. `to` in SendParam)
    uint8 flags; // RULE_VALUE
    Amount amount0; // counted against its token's daily cap; over cap is Critical
    Amount amount1; // a second amount, e.g. shares next to assets
  }

  /* ============ Global States ============ */
  // delegatecall targets allowed for every Safe (MultiSendCallOnly only), fixed at deploy
  mapping(address => bool) public delegateAllowed;

  // account => executors
  mapping(address => EnumerableSet.AddressSet) private _executors;
  // account => auditors
  mapping(address => EnumerableSet.AddressSet) private _auditors;
  // account => safeTxHash => approval
  mapping(address => mapping(bytes32 => Approval)) public approvals;

  // account => recipient => allowlisted
  mapping(address => mapping(address => bool)) public isRecipient;
  // account => token (address(0) = native) => daily cap
  mapping(address => mapping(address => uint256)) public cap;
  // account => token => what successful txs used of the cap; it frees up linearly at `cap` per 24h, so any period
  // of length w moves at most cap * (1 + w / 24h) on the cap-limited paths (no doubling at midnight)
  mapping(address => mapping(address => Usage)) private _usage;
  // account => target => selector => rule
  mapping(address => mapping(address => mapping(bytes4 => Rule))) private _rules;
  // account => token => spender => largest allowance a Routine tx may leave (0 = not a listed spender)
  mapping(address => mapping(address => mapping(address => uint256))) public allowanceCap;

  // account => escape id => executable from
  mapping(address => mapping(bytes32 => uint256)) public escapeEta;

  /* ============ Events ============ */
  event ExecutorAdded(address indexed account, address indexed executor);
  event ExecutorRemoved(address indexed account, address indexed executor);
  event AuditorAdded(address indexed account, address indexed auditor);
  event AuditorRemoved(address indexed account, address indexed auditor);
  event Approved(address indexed account, bytes32 indexed safeTxHash, address indexed auditor, uint256 count);
  event Revoked(address indexed account, bytes32 indexed safeTxHash, address indexed auditor);
  event RecipientSet(address indexed account, address indexed recipient, bool allowed);
  event CapSet(address indexed account, address indexed token, uint256 amount);
  event AllowanceCapSet(address indexed account, address indexed token, address indexed spender, uint256 amount);
  event RuleSet(address indexed account, address indexed target, bytes4 selector, Rule rule);
  event EscapeProposed(address indexed account, bytes32 indexed id, uint256 eta);
  event EscapeCancelled(address indexed account, bytes32 indexed id);
  event EscapeExecuted(address indexed account, bytes32 indexed id);
  event TxAuthorized(address indexed account, bytes32 indexed safeTxHash, uint8 tier, bool emergency);
  event SafeTxData(
    address to,
    uint256 value,
    bytes data,
    uint8 operation,
    uint256 safeTxGas,
    uint256 baseGas,
    uint256 gasPrice,
    address gasToken,
    address refundReceiver,
    uint256 nonce,
    bytes32 messagehash
  );

  constructor(address[] memory _delegateTargets) {
    for (uint256 i; i < _delegateTargets.length; i++) {
      delegateAllowed[_delegateTargets[i]] = true;
    }
  }

  // solhint-disable-next-line payable-fallback
  fallback() external {
    // We don't revert on fallback to avoid issues in case of a Safe upgrade
    // E.g. The expected check method might change and then the Safe would be locked.
  }

  modifier onlyContract() {
    require(isContract(msg.sender), "SafeGuard: Contract is not allowed");
    _;
  }

  modifier onlyAuditor(address _vault) {
    require(_auditors[_vault].contains(msg.sender), "SafeGuard: NotAuditor");
    _;
  }

  /* ============ Auditors ============ */

  /// @notice Approve safeTxHashes the auditor recomputed independently; the tier is decided at execution.
  /// Same ABI as the previous SafeGuard. Each hash already commits to its nonce, so `_nonce_list` is only sanity-checked.
  /// Re-adding a live approval is a no-op (bot retries do not revert); re-adding an expired one renews it.
  function addMessageHash(
    address _vault,
    uint256[] memory _nonce_list,
    bytes32[] memory _hash_list
  ) external onlyAuditor(_vault) {
    require(_nonce_list.length == _hash_list.length, "SafeGuard: ZeroHash");
    uint256 current = ISafe(_vault).nonce();
    for (uint256 i; i < _hash_list.length; ++i) {
      require(_hash_list[i] != bytes32(0), "SafeGuard: ZeroHash");
      require(_nonce_list[i] >= current, "SafeGuard: Nonce not valid");
      _approve(_vault, _hash_list[i]);
    }
  }

  /// @notice Withdraw the caller's own approvals, e.g. after spotting a bad tx. Other auditors' approvals stay.
  function revokeMessageHash(address _vault, bytes32[] calldata _hash_list) external onlyAuditor(_vault) {
    for (uint256 i; i < _hash_list.length; ++i) {
      Approval storage a = approvals[_vault][_hash_list[i]];
      if (a.a1 == msg.sender) (a.a1, a.t1) = (address(0), 0);
      else if (a.a2 == msg.sender) (a.a2, a.t2) = (address(0), 0);
      else continue;
      emit Revoked(_vault, _hash_list[i], msg.sender);
    }
  }

  function _approve(address _vault, bytes32 _hash) private {
    Approval storage a = approvals[_vault][_hash];
    (uint256 c, uint256 first, ) = _count(_vault, a);
    if (c != 0 && block.timestamp >= first + HASH_TTL) {
      delete approvals[_vault][_hash];
      c = 0;
    }
    if (a.a1 == msg.sender || a.a2 == msg.sender) return;
    if (!_live(_vault, a.a1)) (a.a1, a.t1) = (msg.sender, uint64(block.timestamp));
    else if (!_live(_vault, a.a2)) (a.a2, a.t2) = (msg.sender, uint64(block.timestamp));
    else return;
    emit Approved(_vault, _hash, msg.sender, c + 1);
  }

  function _live(address _vault, address _auditor) private view returns (bool) {
    return _auditor != address(0) && _auditors[_vault].contains(_auditor);
  }

  /// @return c valid approvals, first / second their timestamps in order (second is 0 unless c == 2)
  function _count(address _vault, Approval storage a) private view returns (uint256 c, uint256 first, uint256 second) {
    bool v1 = _live(_vault, a.a1);
    bool v2 = _live(_vault, a.a2);
    if (v1 && v2) return (2, a.t1 < a.t2 ? a.t1 : a.t2, a.t1 < a.t2 ? a.t2 : a.t1);
    if (v1) return (1, a.t1, 0);
    if (v2) return (1, a.t2, 0);
  }

  /* ============ Escape hatch ============ */

  function auditorEscapeId(address _old, address _new) public pure returns (bytes32) {
    return keccak256(abi.encode("auditor", _old, _new));
  }

  function guardEscapeId(address _guard) public pure returns (bytes32) {
    return keccak256(abi.encode("guard", _guard));
  }

  /// @notice Owners replace (or, with `_new` = 0, remove) an auditor after ESCAPE_DELAY. Needs no auditor approval.
  function proposeAuditorReplacement(address _old, address _new) external onlyContract {
    EnumerableSet.AddressSet storage axe = _auditors[msg.sender];
    require(axe.contains(_old), "SafeGuard: InvalidAuditor");
    require(_new == address(0) || !axe.contains(_new), "SafeGuard: AuditorExists");
    _propose(auditorEscapeId(_old, _new));
  }

  /// @notice Owners may run `setGuard(_guard)` without auditor approval after ESCAPE_DELAY.
  function proposeGuardChange(address _guard) external onlyContract {
    _propose(guardEscapeId(_guard));
  }

  /// @dev Proposing again restarts the delay, also for an expired escape.
  function _propose(bytes32 _id) private {
    uint256 eta = block.timestamp + ESCAPE_DELAY;
    escapeEta[msg.sender][_id] = eta;
    emit EscapeProposed(msg.sender, _id, eta);
  }

  /// @notice The Safe withdraws its own escape. Needs no auditor approval.
  function cancelEscape(bytes32 _id) external onlyContract {
    require(escapeEta[msg.sender][_id] != 0, "SafeGuard: NoEscape");
    delete escapeEta[msg.sender][_id];
    emit EscapeCancelled(msg.sender, _id);
  }

  /// @notice Anyone can apply a matured auditor escape within its window.
  function executeAuditorReplacement(address _vault, address _old, address _new) external {
    _consumeEscape(_vault, auditorEscapeId(_old, _new));
    _replaceAuditor(_vault, _old, _new);
  }

  function _consumeEscape(address _vault, bytes32 _id) private {
    uint256 eta = escapeEta[_vault][_id];
    require(eta != 0 && block.timestamp >= eta, "SafeGuard: EscapeNotReady");
    require(block.timestamp < eta + ESCAPE_WINDOW, "SafeGuard: EscapeExpired");
    delete escapeEta[_vault][_id];
    emit EscapeExecuted(_vault, _id);
  }

  /* ============ Safe configuration (msg.sender = Safe) ============ */

  function addExecutors(address[] calldata _executorsList) external onlyContract {
    require(_executorsList.length > 0, "SafeGuard: InvalidExecutors");
    for (uint256 i; i < _executorsList.length; i++) _addExecutor(_executorsList[i]);
  }

  function addExecutor(address _executor) external onlyContract {
    _addExecutor(_executor);
  }

  function _addExecutor(address _executor) private {
    require(_executor != address(0), "SafeGuard: ZeroAddress");
    require(_executors[msg.sender].add(_executor), "SafeGuard: ExecutorExists");
    emit ExecutorAdded(msg.sender, _executor);
  }

  /// @dev An empty executor list means any address may execute (intended).
  function removeExecutor(address _executor) external onlyContract {
    require(_executors[msg.sender].remove(_executor), "SafeGuard: InvalidExecutor");
    emit ExecutorRemoved(msg.sender, _executor);
  }

  function addAuditors(address[] calldata _auditorsList) external onlyContract {
    require(_auditorsList.length > 0, "SafeGuard: InvalidAuditors");
    for (uint256 i; i < _auditorsList.length; i++) _addAuditor(msg.sender, _auditorsList[i]);
  }

  function addAuditor(address _auditor) external onlyContract {
    _addAuditor(msg.sender, _auditor);
  }

  function _addAuditor(address _vault, address _auditor) private {
    require(_auditor != address(0), "SafeGuard: ZeroAddress");
    require(_auditors[_vault].add(_auditor), "SafeGuard: AuditorExists");
    emit AuditorAdded(_vault, _auditor);
  }

  function removeAuditor(address _auditor) external onlyContract {
    _replaceAuditor(msg.sender, _auditor, address(0));
  }

  /// @dev A removed auditor's approvals stop counting at once. A plain removal must leave MIN_AUDITORS.
  function _replaceAuditor(address _vault, address _old, address _new) private {
    EnumerableSet.AddressSet storage axe = _auditors[_vault];
    require(axe.remove(_old), "SafeGuard: InvalidAuditor");
    emit AuditorRemoved(_vault, _old);
    if (_new != address(0)) _addAuditor(_vault, _new);
    else require(axe.length() >= MIN_AUDITORS, "SafeGuard: TooFewAuditors");
  }

  function addRecipients(address[] calldata _list) external onlyContract {
    for (uint256 i; i < _list.length; i++) {
      require(_list[i] != address(0), "SafeGuard: ZeroAddress");
      isRecipient[msg.sender][_list[i]] = true;
      emit RecipientSet(msg.sender, _list[i], true);
    }
  }

  function removeRecipient(address _recipient) external onlyContract {
    require(isRecipient[msg.sender][_recipient], "SafeGuard: InvalidRecipient");
    isRecipient[msg.sender][_recipient] = false;
    emit RecipientSet(msg.sender, _recipient, false);
  }

  /// @notice Daily cap of `_token` (address(0) = native), shared by transfers and ruled amount params.
  function setCap(address _token, uint256 _amount) external onlyContract {
    cap[msg.sender][_token] = _amount;
    emit CapSet(msg.sender, _token, _amount);
  }

  /// @notice Lists `_spender` for `_token`: an approve / increaseAllowance leaving at most `_amount` is Routine.
  /// `_amount` = 0 removes the spender.
  function setAllowanceCap(address _token, address _spender, uint256 _amount) external onlyContract {
    require(_spender != address(0), "SafeGuard: ZeroAddress");
    allowanceCap[msg.sender][_token][_spender] = _amount;
    emit AllowanceCapSet(msg.sender, _token, _spender, _amount);
  }

  function setRule(address _target, bytes4 _selector, Rule calldata _rule) external onlyContract {
    require(_rule.tier == PAUSE || _rule.tier == ROUTINE, "SafeGuard: InvalidTier");
    require(_target != address(0) && _target != msg.sender && _target != address(this), "SafeGuard: InvalidTarget");
    require(!_denied(_selector), "SafeGuard: DeniedSelector");
    // transfer / approve / increaseAllowance / transferFrom are always decoded by the guard, never by a rule
    require(
      _selector != ITokenOps.transfer.selector &&
        _selector != ITokenOps.approve.selector &&
        _selector != ITokenOps.increaseAllowance.selector &&
        _selector != ITokenOps.transferFrom.selector,
      "SafeGuard: TokenSelector"
    );
    require(_rule.amount0.mode <= AMT_ZERO && _rule.amount1.mode <= AMT_ZERO, "SafeGuard: InvalidAmount");
    require(_rule.flags <= RULE_VALUE, "SafeGuard: InvalidFlags");
    // moving funds needs an auditor: Pause rules carry no amount and no value
    require(
      _rule.tier == ROUTINE || (_rule.amount0.mode == AMT_NONE && _rule.amount1.mode == AMT_NONE && _rule.flags == 0),
      "SafeGuard: InvalidAmount"
    );
    _rules[msg.sender][_target][_selector] = _rule;
    emit RuleSet(msg.sender, _target, _selector, _rule);
  }

  function removeRule(address _target, bytes4 _selector) external onlyContract {
    require(_rules[msg.sender][_target][_selector].tier != 0, "SafeGuard: InvalidRule");
    delete _rules[msg.sender][_target][_selector];
    Rule memory none;
    emit RuleSet(msg.sender, _target, _selector, none);
  }

  function _denied(bytes4 s) private pure returns (bool) {
    return
      s == IDenied.upgradeTo.selector ||
      s == IDenied.upgradeToAndCall.selector ||
      s == IDenied.upgrade.selector ||
      s == IDenied.upgradeAndCall.selector ||
      s == IDenied.grantRole.selector ||
      s == IDenied.revokeRole.selector ||
      s == IDenied.renounceRole.selector ||
      s == IDenied.beginDefaultAdminTransfer.selector ||
      s == IDenied.transferOwnership.selector ||
      s == IDenied.renounceOwnership.selector ||
      s == IDenied.setOwner.selector ||
      s == IDenied.changeAdmin.selector ||
      s == IDenied.changeProxyAdmin.selector ||
      s == IDenied.setPendingAdmin.selector ||
      s == IDenied._setPendingAdmin.selector ||
      s == IDenied.unpause.selector;
  }

  /* ============ Views ============ */

  function getVaultNonce(address _vault) external view returns (uint256) {
    return ISafe(_vault).nonce();
  }

  function executors(address _vault) external view returns (address[] memory) {
    return _executors[_vault].values();
  }

  function auditors(address _vault) external view returns (address[] memory) {
    return _auditors[_vault].values();
  }

  function getRule(address _vault, address _target, bytes4 _selector) external view returns (Rule memory) {
    return _rules[_vault][_target][_selector];
  }

  function isContract(address addr) internal view returns (bool) {
    uint size;
    assembly {
      size := extcodesize(addr)
    }
    return size > 0;
  }

  /* ============ Guard ============ */

  /**
   * @notice Called by the Safe contract before a transaction is executed.
   * @param msgSender Executor of the transaction.
   */
  function checkTransaction(
    address to,
    uint256 value,
    bytes calldata data,
    Enum.Operation operation,
    uint256 safeTxGas,
    uint256 baseGas,
    uint256 gasPrice,
    address gasToken,
    address payable refundReceiver,
    bytes memory,
    address msgSender
  ) external override {
    // No Safe tx may start while another one of the same Safe is classified, not even an escape call or a
    // rejection: its checkAfterExecution would settle the running tx early (caps, allowance and settings checks).
    require(_tload(_tk(T_ACTIVE, msg.sender, 0)) == 0, "SafeGuard: Reentrant");
    // Safe pays (gasUsed + baseGas) * gasPrice of gasToken to refundReceiver when gasPrice > 0. Never allow it.
    require(gasPrice == 0, "SafeGuard: NoRefund");
    if (operation == Enum.Operation.DelegateCall) {
      require(delegateAllowed[to], "SafeGuard: DelegateCallBlocked");
    }
    // the escape hatch needs the owners only: no executor, no auditor
    if (value == 0 && operation == Enum.Operation.Call && _exempt(to, data, safeTxGas)) return;
    if (_executors[msg.sender].length() != 0) {
      require(_executors[msg.sender].contains(msgSender), "SafeGuard: NotExecutor");
    }
    if (_auditors[msg.sender].length() == 0) return;

    // pure nonce-burning rejection: self, empty, every field zero
    if (
      to == msg.sender &&
      value == 0 &&
      data.length == 0 &&
      operation == Enum.Operation.Call &&
      safeTxGas == 0 &&
      baseGas == 0 &&
      gasToken == address(0) &&
      refundReceiver == address(0)
    ) return;

    bytes32 hash = encodeTransactionData(
      to,
      value,
      data,
      operation,
      safeTxGas,
      baseGas,
      gasPrice,
      gasToken,
      refundReceiver,
      ISafe(msg.sender).nonce() - 1
    );
    _authorize(to, value, data, operation, hash);
    emit SafeTxData(
      to,
      value,
      data,
      uint8(operation),
      safeTxGas,
      baseGas,
      gasPrice,
      gasToken,
      refundReceiver,
      ISafe(msg.sender).nonce() - 1,
      hash
    );
  }

  /**
   * @notice Called by the Safe after a transaction is executed, on the guard that was set when it started.
   * @dev Settles what checkTransaction recorded for this Safe. Nothing to settle for the escape hatch, rejections
   * and Safes without auditors.
   */
  function checkAfterExecution(bytes32, bool success) external override {
    // the Safe calls with exactly (bytes32, bool); a call forwarded by a fallback handler carries the original
    // sender appended and must not settle the running tx early
    if (msg.data.length != 68) return;
    address s = msg.sender;
    if (_tload(_tk(T_ACTIVE, s, 0)) == 0) return;
    _tstore(_tk(T_ACTIVE, s, 0), 0);

    // Safe settings may only change through the tx's own self-calls that target them
    uint256 snapshot = _tload(_tk(T_SNAPSHOT, s, 0));
    if (snapshot != 0) {
      _tstore(_tk(T_SNAPSHOT, s, 0), 0);
      uint8 skip = uint8(_tload(_tk(T_SKIP, s, 0)));
      _tstore(_tk(T_SKIP, s, 0), 0);
      require(uint256(_snapshot(s, skip)) == snapshot, "SafeGuard: SafeChanged");
    }

    // a Routine tx may leave each approved spender at most its allowance cap, whatever else the tx did
    uint256 n = _tload(_tk(T_ALLOWANCES, s, 0));
    if (n != 0) {
      _tstore(_tk(T_ALLOWANCES, s, 0), 0);
      for (uint256 i; i < n; i++) {
        address token = address(uint160(_tload(_tk(T_ALLOWANCES, s, 2 * i + 1))));
        address spender = address(uint160(_tload(_tk(T_ALLOWANCES, s, 2 * i + 2))));
        (bool ok, uint256 left) = _allowanceOf(token, s, spender);
        require(ok && left <= allowanceCap[s][token][spender], "SafeGuard: AllowanceCap");
      }
    }

    // amounts count against the daily cap only if they moved: a failed inner call (safeTxGas != 0) moved nothing
    n = _tload(_tk(T_TOKENS, s, 0));
    if (n != 0) {
      _tstore(_tk(T_TOKENS, s, 0), 0);
      for (uint256 i; i < n; i++) {
        address token = address(uint160(_tload(_tk(T_TOKENS, s, i + 1))));
        bytes32 k = _tk(T_PENDING, s, uint160(token));
        uint256 amt = _tload(k);
        _tstore(k, 0);
        if (success) _usage[s][token] = Usage(used(s, token) + amt, block.timestamp);
      }
    }
  }

  /// @notice How much of `_token`'s daily cap is in use now.
  function used(address _vault, address _token) public view returns (uint256) {
    Usage storage u = _usage[_vault][_token];
    uint256 amount = u.amount;
    if (amount == 0) return 0;
    uint256 elapsed = block.timestamp - u.at;
    if (elapsed >= 1 days) return 0;
    uint256 freed = Math.mulDiv(cap[_vault][_token], elapsed, 1 days);
    return amount > freed ? amount - freed : 0;
  }

  /// @dev Escape calls on this guard, and a matured escape `setGuard` on the Safe, need no auditor approval.
  /// The escape `setGuard` needs safeTxGas = 0: a failing setGuard then reverts the whole Safe tx, so the escape is
  /// only used up when the guard really changes.
  function _exempt(address to, bytes calldata data, uint256 safeTxGas) private returns (bool) {
    if (data.length < 4) return false;
    bytes4 sel = bytes4(data[:4]);
    if (to == address(this)) {
      return
        (sel == this.proposeAuditorReplacement.selector && data.length == 68) ||
        ((sel == this.proposeGuardChange.selector || sel == this.cancelEscape.selector) && data.length == 36);
    }
    if (to == msg.sender && sel == IGuardManager.setGuard.selector && data.length == 36 && safeTxGas == 0) {
      bytes32 id = guardEscapeId(_addr(data, 4));
      uint256 eta = escapeEta[msg.sender][id];
      if (eta != 0 && block.timestamp >= eta && block.timestamp < eta + ESCAPE_WINDOW) {
        _consumeEscape(msg.sender, id);
        return true;
      }
    }
    return false;
  }

  function _authorize(address to, uint256 value, bytes calldata data, Enum.Operation operation, bytes32 hash) private {
    address s = msg.sender;
    _tstore(_tk(T_ACTIVE, s, 0), 1); // checkTransaction already refused a nested tx

    uint8 tier;
    bool emergency;
    uint8 skip;
    if (operation == Enum.Operation.DelegateCall) {
      (tier, emergency, skip) = _classifyBatch(s, data);
    } else {
      (tier, emergency) = _classify(s, to, value, data);
      if (to == s) skip = _selfTargets(data);
    }
    emergency = emergency && tier == CRITICAL; // the emergency path only exists for Critical
    if (tier != PAUSE) _checkApproval(s, hash, tier, emergency);
    // allowance caps bind the no-delay path only: an approved Critical / Config tx may leave any allowance
    if (tier != ROUTINE) _tstore(_tk(T_ALLOWANCES, s, 0), 0);
    // self-calls were approved to change the settings they target; every other setting must stay as it is
    if (skip != F_ALL) {
      _tstore(_tk(T_SKIP, s, 0), skip);
      _tstore(_tk(T_SNAPSHOT, s, 0), uint256(_snapshot(s, skip)));
    }
    emit TxAuthorized(s, hash, tier, emergency);
  }

  /// @dev Settings a self-call with `data` may change. An unknown self-call is Config: any.
  function _selfTargets(bytes calldata data) private pure returns (uint8) {
    if (data.length < 4) return 0; // receive / fallback: no setting
    bytes4 sel = bytes4(data[:4]);
    if (
      sel == IOwnerManager.addOwnerWithThreshold.selector ||
      sel == IOwnerManager.removeOwner.selector ||
      sel == IOwnerManager.swapOwner.selector ||
      sel == IOwnerManager.changeThreshold.selector
    ) return F_OWNERS;
    if (sel == IModuleManager.enableModule.selector || sel == IModuleManager.disableModule.selector) return F_MODULES;
    if (sel == IGuardManager.setGuard.selector) return F_GUARD;
    if (sel == IFallbackManager.setFallbackHandler.selector) return F_FALLBACK;
    return F_ALL;
  }

  function _checkApproval(address s, bytes32 hash, uint8 tier, bool emergency) private view {
    (uint256 c, uint256 first, uint256 second) = _count(s, approvals[s][hash]);
    require(c >= (tier == CONFIG ? 2 : 1), "SafeGuard: NotApproved");
    require(block.timestamp < first + HASH_TTL, "SafeGuard: Expired");
    if (tier == CONFIG) require(block.timestamp >= second + DELAY, "SafeGuard: Timelocked");
    else if (tier == CRITICAL && !(emergency && c == 2)) {
      require(block.timestamp >= first + DELAY, "SafeGuard: Timelocked");
    }
  }

  /// @dev Hash of everything a Safe tx could change to take over the Safe or switch this guard off, leaving out the
  /// settings in `skip`. Never 0 in practice.
  function _snapshot(address s, uint8 skip) private view returns (bytes32 h) {
    IStorageAccessible st = IStorageAccessible(s);
    if (skip & F_OWNERS == 0) h = keccak256(abi.encode(h, ISafe(s).getOwners(), ISafe(s).getThreshold()));
    if (skip & F_MODULES == 0) {
      (address[] memory modules, address next) = ISafe(s).getModulesPaginated(SENTINEL, 16);
      h = keccak256(abi.encode(h, modules, next));
    }
    if (skip & F_GUARD == 0) h = keccak256(abi.encode(h, st.getStorageAt(uint256(GUARD_SLOT), 1)));
    if (skip & F_FALLBACK == 0) h = keccak256(abi.encode(h, st.getStorageAt(uint256(FALLBACK_HANDLER_SLOT), 1)));
    if (skip & F_SINGLETON == 0) h = keccak256(abi.encode(h, st.getStorageAt(0, 1)));
  }

  /* ============ Classification ============ */

  /// @dev multiSend(bytes) on MultiSendCallOnly: strictest inner tier, emergency only if every op allows it.
  /// `skip`: the settings its self-calls may change.
  function _classifyBatch(address s, bytes calldata data) private returns (uint8 t, bool e, uint8 skip) {
    require(data.length >= 4 && bytes4(data[:4]) == IMultiSend.multiSend.selector, "SafeGuard: NotMultiSend");
    uint256 p = 4 + _word(data, 4);
    uint256 end = p + 32 + _word(data, p);
    p += 32;
    require(end <= data.length, "SafeGuard: BadBatch");
    e = true;
    while (p < end) {
      require(uint8(data[p]) == 0, "SafeGuard: InnerDelegateCall");
      address to = address(uint160(_word(data, p + 1) >> 96));
      uint256 v = _word(data, p + 21);
      uint256 len = _word(data, p + 53);
      bytes calldata inner = data[p + 85:p + 85 + len];
      p += 85 + len;
      if (to == s) skip |= _selfTargets(inner);
      // to == 0 is a plain call to address(0): the allowlisted MultiSendCallOnly versions (1.3.0, 1.4.1) do not
      // replace it with the Safe, so value sent there is burnt and counts as a native transfer
      (uint8 ti, bool ei) = _classify(s, to, v, inner);
      if (ti > t) t = ti;
      e = e && ei;
    }
    require(p == end, "SafeGuard: BadBatch");
    if (t == 0) t = ROUTINE;
  }

  function _classify(address s, address to, uint256 value, bytes calldata data) private returns (uint8 t, bool e) {
    if (to == s) (t, e) = _selfCall(s, data);
    else if (to == address(this)) (t, e) = (CONFIG, false); // any change to the guard's own lists
    else if (data.length == 0) (t, e) = (value == 0 ? CRITICAL : 0, true);
    else if (data.length < 4) (t, e) = (CRITICAL, true);
    else (t, e) = _externalCall(s, to, data);
    if (value != 0 && to != s) {
      // a ruled call flagged RULE_VALUE may pay the target (e.g. a bridge fee) within the native cap
      bool fee = data.length >= 4 && to != address(this) && _rules[s][to][bytes4(data[:4])].flags & RULE_VALUE != 0;
      (uint8 vt, bool ve) = fee ? _capSpend(s, address(0), value) : _spend(s, address(0), to, value);
      if (fee) ve = vt == ROUTINE; // the target is no recipient: a fee over the cap never takes the emergency path
      if (vt > t) t = vt;
      e = e && ve;
    }
  }

  function _selfCall(address s, bytes calldata data) private view returns (uint8, bool) {
    bytes4 sel = data.length >= 4 ? bytes4(data[:4]) : bytes4(0);
    // with the guard as fallback handler anyone could call it as the Safe (config, hooks): never allowed
    if (sel == IFallbackManager.setFallbackHandler.selector && data.length >= 36) {
      require(_addr(data, 4) != address(this), "SafeGuard: GuardAsFallbackHandler");
    }
    if (sel == IOwnerManager.removeOwner.selector && data.length >= 100) {
      return (_word(data, 68) >= ISafe(s).getThreshold() ? CRITICAL : CONFIG, true);
    }
    if (sel == IOwnerManager.changeThreshold.selector && data.length >= 36) {
      return (_word(data, 4) >= ISafe(s).getThreshold() ? CRITICAL : CONFIG, true);
    }
    // swapOwner brings in a new key: Critical, never on the emergency path
    if (sel == IOwnerManager.swapOwner.selector) return (CRITICAL, false);
    return (CONFIG, false);
  }

  /// @dev Token transfers / approvals the guard decodes, then allowlisted calls. Calldata too short for the
  /// params it claims is Critical and never emergency.
  function _externalCall(address s, address to, bytes calldata data) private returns (uint8, bool) {
    bytes4 sel = bytes4(data[:4]);
    if (sel == ITokenOps.approve.selector || sel == ITokenOps.increaseAllowance.selector) {
      if (data.length < 68) return (CRITICAL, false);
      return _allow(s, to, _addr(data, 4), _word(data, 36), sel == ITokenOps.increaseAllowance.selector);
    }
    if (sel == ITokenOps.transfer.selector) {
      if (data.length < 68) return (CRITICAL, false);
      return _spend(s, to, _addr(data, 4), _word(data, 36));
    }
    if (sel == ITokenOps.transferFrom.selector) {
      if (data.length < 100) return (CRITICAL, false);
      return _spend(s, to, _addr(data, 36), _word(data, 68));
    }
    return _ruled(s, to, sel, data);
  }

  /// @dev A call to an allowlisted (target, selector): its rule's tier when every recipient param is the Safe or
  /// allowlisted and every amount param fits its token's daily cap.
  function _ruled(address s, address to, bytes4 sel, bytes calldata data) private returns (uint8 t, bool e) {
    Rule memory r = _rules[s][to][sel];
    if (r.tier == 0) return (CRITICAL, true);
    for (uint256 i; r.recipientWords >> i != 0; i++) {
      if ((r.recipientWords >> i) & 1 == 0) continue;
      if (!_recipientAt(s, data, uint8(i), 0)) return (CRITICAL, false);
    }
    if (r.recipientInner != 0 && !_recipientAt(s, data, r.recipientWord, r.recipientInner)) return (CRITICAL, false);
    (t, e) = _amountAt(s, to, data, r.amount0, r.tier, true);
    (t, e) = _amountAt(s, to, data, r.amount1, t, e);
  }

  function _recipientAt(address s, bytes calldata data, uint8 word, uint8 inner) private view returns (bool) {
    (bool found, uint256 w) = _ref(data, word, inner);
    if (!found || w >> 160 != 0) return false; // e.g. a non-EVM bridge recipient
    address r = address(uint160(w));
    return r == s || isRecipient[s][r];
  }

  /// @dev Folds amount param `a` into tier `t` / emergency `e`. Over cap is Critical, emergency-eligible.
  function _amountAt(
    address s,
    address to,
    bytes calldata data,
    Amount memory a,
    uint8 t,
    bool e
  ) private returns (uint8, bool) {
    if (a.mode == AMT_NONE) return (t, e);
    (bool found, uint256 amt) = _ref(data, a.word, a.inner);
    if (!found) return (CRITICAL, false);
    uint8 at = ROUTINE;
    if (a.mode == AMT_ZERO) {
      if (amt != 0) at = CRITICAL;
    } else {
      address token = a.token;
      if (a.mode == AMT_TARGET) token = to;
      else if (a.mode == AMT_WORD) {
        (bool f, uint256 w) = _ref(data, a.tokenWord, 0);
        if (!f || w >> 160 != 0) return (CRITICAL, false);
        token = address(uint160(w));
      }
      (at, ) = _capSpend(s, token, amt);
    }
    return (at > t ? at : t, e);
  }

  /// @dev Transfer of `amt` of `token` to `r`. To an allowlisted recipient within the daily cap it is Routine.
  function _spend(address s, address token, address r, uint256 amt) private returns (uint8, bool) {
    if (r == s) return (ROUTINE, true);
    if (!isRecipient[s][r]) return (CRITICAL, false);
    return _capSpend(s, token, amt);
  }

  /// @dev Counts `amt` of `token` against its daily cap, on top of what is in use and what this tx already counted;
  /// it is committed after execution if the tx succeeded. Over cap: Critical, not counted.
  function _capSpend(address s, address token, uint256 amt) private returns (uint8, bool) {
    if (amt == 0) return (ROUTINE, true);
    bytes32 k = _tk(T_PENDING, s, uint160(token));
    uint256 pending = _tload(k);
    uint256 inUse = used(s, token);
    uint256 c = cap[s][token];
    if (inUse > c || pending > c - inUse || amt > c - inUse - pending) return (CRITICAL, true);
    if (pending == 0) {
      bytes32 nk = _tk(T_TOKENS, s, 0);
      uint256 n = _tload(nk) + 1;
      _tstore(nk, n);
      _tstore(_tk(T_TOKENS, s, n), uint160(token));
    }
    _tstore(k, pending + amt);
    return (ROUTINE, true);
  }

  /// @dev approve / increaseAllowance of `amt` of `token` to `sp`. Routine when the spender is listed, the allowance
  /// it leaves fits the spender's allowance cap, and `amt` fits the token's daily cap: what a spender can pull is
  /// granted from the same daily budget as transfers. The full amount counts, also when re-approving an allowance
  /// still in place, because earlier calls in the same tx may already have spent it. The allowance the tx leaves is
  /// checked again after execution. Revoking (approve 0) is always Routine.
  function _allow(address s, address token, address sp, uint256 amt, bool increase) private returns (uint8, bool) {
    if (!increase && amt == 0) return (ROUTINE, true);
    uint256 c = allowanceCap[s][token][sp];
    if (c == 0) return (CRITICAL, false);
    if (amt > c) return (CRITICAL, true);
    // no ERC20 allowance to measure (e.g. ERC721 approve shares the selector): not Routine
    (bool ok, uint256 cur) = _allowanceOf(token, s, sp);
    if (!ok || (increase && cur > c - amt)) return (CRITICAL, true);
    (uint8 t, ) = _capSpend(s, token, amt);
    if (t != ROUTINE) return (CRITICAL, true);
    _checkAllowanceAfter(s, token, sp);
    return (ROUTINE, true);
  }

  function _checkAllowanceAfter(address s, address token, address sp) private {
    bytes32 nk = _tk(T_ALLOWANCES, s, 0);
    uint256 n = _tload(nk);
    _tstore(nk, n + 1);
    _tstore(_tk(T_ALLOWANCES, s, 2 * n + 1), uint160(token));
    _tstore(_tk(T_ALLOWANCES, s, 2 * n + 2), uint160(sp));
  }

  function _allowanceOf(address token, address owner, address spender) private view returns (bool ok, uint256 a) {
    bytes memory ret;
    (ok, ret) = token.staticcall(abi.encodeCall(ITokenOps.allowance, (owner, spender)));
    ok = ok && ret.length >= 32;
    if (ok) a = abi.decode(ret, (uint256));
  }

  /// @dev Head word `word` of the call's params or, with inner = k > 0, word k - 1 of the dynamic param that head
  /// word points to. found = false when the calldata is too short to hold it.
  function _ref(bytes calldata d, uint8 word, uint8 inner) private pure returns (bool found, uint256 v) {
    uint256 p = 4 + 32 * uint256(word);
    if (p + 32 > d.length) return (false, 0);
    v = uint256(bytes32(d[p:p + 32]));
    if (inner == 0) return (true, v);
    if (v > d.length) return (false, 0);
    p = 4 + v + 32 * (uint256(inner) - 1);
    if (p + 32 > d.length) return (false, 0);
    return (true, uint256(bytes32(d[p:p + 32])));
  }

  function _word(bytes calldata d, uint256 off) private pure returns (uint256) {
    require(off + 32 <= d.length, "SafeGuard: ShortData");
    return uint256(bytes32(d[off:off + 32]));
  }

  function _addr(bytes calldata d, uint256 off) private pure returns (address) {
    uint256 w = _word(d, off);
    require(w >> 160 == 0, "SafeGuard: DirtyAddress");
    return address(uint160(w));
  }

  /* ============ Transient storage ============ */

  function _tk(uint256 tag, address s, uint256 x) private pure returns (bytes32) {
    return keccak256(abi.encode(tag, s, x));
  }

  function _tload(bytes32 k) private view returns (uint256 v) {
    assembly {
      v := tload(k)
    }
  }

  function _tstore(bytes32 k, uint256 v) private {
    assembly {
      tstore(k, v)
    }
  }

  /// @dev SafeTx struct hash (no EIP-712 domain) - the hash auditors approve. Same scheme as the previous SafeGuard.
  function encodeTransactionData(
    address to,
    uint256 value,
    bytes memory data,
    Enum.Operation operation,
    uint256 safeTxGas,
    uint256 baseGas,
    uint256 gasPrice,
    address gasToken,
    address refundReceiver,
    uint256 _nonce
  ) public pure returns (bytes32) {
    return
      keccak256(
        abi.encode(
          SAFE_TX_TYPEHASH,
          to,
          value,
          keccak256(data),
          operation,
          safeTxGas,
          baseGas,
          gasPrice,
          gasToken,
          refundReceiver,
          _nonce
        )
      );
  }
}
