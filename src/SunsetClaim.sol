// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { AccessControlEnumerableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MerkleProof } from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title Sunset Claim
 * @author Lista DAO
 * @dev Pays out the balances that users held in a decommissioned contract.
 *      Same claim logic, leaf encoding, token whitelist and two-step merkle root as
 *      LendingRewardsDistributorV2, with these differences:
 *      - claims end at `claimDeadline`, which can only be moved later
 *      - there is no emergency withdrawal: no role can take funds out before `claimDeadline`;
 *        after it, MANAGER can sweep the remainder
 *      - MANAGER can also set and accept the merkle root, and can do so while paused
 *      - `waitingPeriod` is fixed at initialization
 *      One contract serves one batch. A second batch gets its own deployment.
 *      The contract does not check its balance against the ledger: fund it with exactly the sum of
 *      the leaves of each token before accepting a merkle root.
 *      Fee-on-transfer and rebasing tokens are not supported; use WBNB for native BNB.
 */
contract SunsetClaim is AccessControlEnumerableUpgradeable, PausableUpgradeable, UUPSUpgradeable {
  using SafeERC20 for IERC20;

  /// @dev current merkle root
  bytes32 public merkleRoot;

  /// @dev Token whitelist
  mapping(address => bool) public tokens;

  /// @dev account => token => amount the account has claimed so far
  mapping(address => mapping(address => uint256)) public claimed;

  /// @dev the next merkle root to be set
  bytes32 public pendingMerkleRoot;

  /// @dev last time pending merkle root was set; max uint when there is none
  uint256 public lastSetTime;

  /// @dev the waiting period before accepting the pending merkle root
  uint256 public waitingPeriod;

  /// @dev last moment a claim is accepted
  uint256 public claimDeadline;

  bytes32 public constant MANAGER = keccak256("MANAGER");
  bytes32 public constant BOT = keccak256("BOT");
  bytes32 public constant PAUSER = keccak256("PAUSER");

  /// @dev longest distance between now and a new claim deadline
  uint256 public constant MAX_CLAIM_PERIOD = 4 * 365 days;

  /// @param amount Amount transferred by this claim
  /// @param totalAmount Full amount the ledger assigns to the account for the token, now fully claimed
  event Claimed(address indexed account, address indexed token, uint256 amount, uint256 totalAmount);
  /// @param totalAmount Full amount the ledger assigns to the account for the token, already fully claimed
  event SkipClaim(address indexed account, address indexed token, uint256 totalAmount);
  event SetPendingMerkleRoot(bytes32 merkleRoot, uint256 lastSetTime);
  event AcceptMerkleRoot(bytes32 merkleRoot, uint256 acceptedTime);
  event SetTokenWhitelist(address indexed token, bool whitelisted);
  event ClaimDeadlineExtended(uint256 claimDeadline);
  event Swept(address indexed token, address indexed to, uint256 amount);

  /// @custom:oz-upgrades-unsafe-allow constructor
  constructor() {
    _disableInitializers();
  }

  /**
   * @param _admin Address of the admin (role admin and upgrades; must be a timelock)
   * @param _manager Address of the manager
   * @param _bot Address of the bot
   * @param _pauser Address of the pauser
   * @param _claimDeadline Last moment a claim is accepted
   * @param _waitingPeriod Delay between setting a pending merkle root and accepting it
   */
  function initialize(
    address _admin,
    address _manager,
    address _bot,
    address _pauser,
    uint256 _claimDeadline,
    uint256 _waitingPeriod
  ) external initializer {
    require(_admin != address(0), "Invalid admin address");
    require(_manager != address(0), "Invalid manager address");
    require(_bot != address(0), "Invalid bot address");
    require(_pauser != address(0), "Invalid pauser address");
    require(_waitingPeriod >= 6 hours && _waitingPeriod <= 7 days, "Invalid waiting period");
    require(
      _claimDeadline > block.timestamp + _waitingPeriod && _claimDeadline <= block.timestamp + MAX_CLAIM_PERIOD,
      "Invalid claim deadline"
    );

    __Pausable_init();
    __AccessControlEnumerable_init();
    __UUPSUpgradeable_init();

    claimDeadline = _claimDeadline;
    waitingPeriod = _waitingPeriod;
    lastSetTime = type(uint256).max;

    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    _grantRole(MANAGER, _manager);
    _grantRole(BOT, _bot);
    _grantRole(PAUSER, _pauser);
    // BOT is granted and revoked by MANAGER
    _setRoleAdmin(BOT, MANAGER);
  }

  /// @dev BOT while not paused, or MANAGER at any time: pausing stops a compromised BOT,
  ///      and MANAGER can still replace a wrong merkle root without reopening claims.
  modifier onlyBotOrManager() {
    if (!hasRole(MANAGER, msg.sender)) {
      _checkRole(BOT);
      _requireNotPaused();
    }
    _;
  }

  /**
   * @dev Batch claim. Can be called by anyone as long as proof is valid.
   *      An item that is already fully claimed is skipped, so a batch cannot be blocked
   *      by someone claiming one of its items first.
   * @param _accounts Addresses of the accounts
   * @param _tokens Addresses of the tokens to claim
   * @param _totalAmounts For each item, the full amount the ledger assigns to the account for the token,
   *        including what the account has already claimed (see `claim`)
   * @param _proofs Merkle proofs of the claims
   */
  function batchClaim(
    address[] memory _accounts,
    address[] memory _tokens,
    uint256[] memory _totalAmounts,
    bytes32[][] memory _proofs
  ) external whenNotPaused {
    require(
      _accounts.length == _tokens.length &&
        _accounts.length == _totalAmounts.length &&
        _accounts.length == _proofs.length,
      "Invalid input lengths"
    );

    for (uint256 i = 0; i < _tokens.length; i++) {
      if (_totalAmounts[i] == claimed[_accounts[i]][_tokens[i]]) {
        emit SkipClaim(_accounts[i], _tokens[i], _totalAmounts[i]);
        continue;
      }
      // a lower total falls through and claim reverts it with "Invalid total amount"
      claim(_accounts[i], _tokens[i], _totalAmounts[i], _proofs[i]);
    }
  }

  /**
   * @dev Claim. Can be called by anyone as long as proof is valid; the token always goes to `_account`.
   * @param _account Address of the account
   * @param _token Address of the token to claim
   * @param _totalAmount The full amount the ledger assigns to `_account` for `_token`, exactly as in the
   *        merkle leaf. It includes what the account has already claimed and is not the amount of this
   *        claim: the call transfers `_totalAmount` minus the amount already claimed.
   * @param _proof Merkle proof of the claim
   */
  function claim(address _account, address _token, uint256 _totalAmount, bytes32[] memory _proof) public whenNotPaused {
    require(block.timestamp <= claimDeadline, "Claim ended");
    require(merkleRoot != bytes32(0), "Invalid merkle root");
    require(tokens[_token], "Token not supported");

    uint256 claimedAmount = claimed[_account][_token];
    require(_totalAmount > claimedAmount, "Invalid total amount");

    bytes32 leaf = keccak256(
      abi.encode(block.chainid, address(this), this.claim.selector, _account, _token, _totalAmount)
    );

    require(MerkleProof.verify(_proof, merkleRoot, leaf), "Invalid proof");

    claimed[_account][_token] = _totalAmount;

    uint256 amount = _totalAmount - claimedAmount;
    IERC20(_token).safeTransfer(_account, amount);

    emit Claimed(_account, _token, amount, _totalAmount);
  }

  /// @dev Set pending merkle root.
  ///      A merkle root that lowers or removes any account must be set while paused: otherwise
  ///      that account can still claim under the current merkle root during the waiting period.
  /// @param _merkleRoot New merkle root to be set as pending
  function setPendingMerkleRoot(bytes32 _merkleRoot) external onlyBotOrManager {
    require(
      _merkleRoot != bytes32(0) &&
        _merkleRoot != pendingMerkleRoot &&
        _merkleRoot != merkleRoot &&
        lastSetTime == type(uint256).max,
      "Invalid new merkle root"
    );

    pendingMerkleRoot = _merkleRoot;
    lastSetTime = block.timestamp;

    emit SetPendingMerkleRoot(_merkleRoot, lastSetTime);
  }

  /// @dev Accept the pending merkle root; it can only be accepted after the waiting period
  function acceptMerkleRoot() external onlyBotOrManager {
    require(pendingMerkleRoot != bytes32(0) && pendingMerkleRoot != merkleRoot, "Invalid pending merkle root");
    require(block.timestamp >= lastSetTime + waitingPeriod, "Not ready to accept");

    merkleRoot = pendingMerkleRoot;
    pendingMerkleRoot = bytes32(0);
    lastSetTime = type(uint256).max;

    emit AcceptMerkleRoot(merkleRoot, block.timestamp);
  }

  /// @dev Revoke the pending merkle root by Manager
  function revokePendingMerkleRoot() external onlyRole(MANAGER) {
    require(pendingMerkleRoot != bytes32(0), "Pending merkle root is zero");

    pendingMerkleRoot = bytes32(0);
    lastSetTime = type(uint256).max;

    emit SetPendingMerkleRoot(bytes32(0), lastSetTime);
  }

  /// @dev Set token whitelist
  /// @param _tokens Addresses of the tokens to be whitelisted
  /// @param _whitelist Boolean array indicating whether the token is whitelisted
  function setTokenWhitelist(address[] memory _tokens, bool[] memory _whitelist) external onlyRole(MANAGER) {
    require(_tokens.length == _whitelist.length, "Invalid input lengths");

    for (uint256 i = 0; i < _tokens.length; i++) {
      require(_tokens[i] != address(0), "Invalid token address");
      tokens[_tokens[i]] = _whitelist[i];

      emit SetTokenWhitelist(_tokens[i], _whitelist[i]);
    }
  }

  /// @dev Move the deadline later, e.g. to give back time lost to a pause. It can never move earlier,
  ///      and it cannot be moved once it has passed (the remainder may already be swept).
  /// @param _claimDeadline New deadline
  function extendClaimDeadline(uint256 _claimDeadline) external onlyRole(MANAGER) {
    require(block.timestamp <= claimDeadline, "Claim ended");
    require(
      _claimDeadline > claimDeadline && _claimDeadline <= block.timestamp + MAX_CLAIM_PERIOD,
      "Invalid claim deadline"
    );
    claimDeadline = _claimDeadline;

    emit ClaimDeadlineExtended(_claimDeadline);
  }

  /// @dev After the deadline, send everything left of a token to `_to`.
  /// @param _token Address of the token to sweep
  /// @param _to Address that receives the token
  function sweep(address _token, address _to) external onlyRole(MANAGER) {
    require(block.timestamp > claimDeadline, "Claim not ended");
    require(_to != address(0), "Invalid receiver address");

    uint256 amount = IERC20(_token).balanceOf(address(this));
    IERC20(_token).safeTransfer(_to, amount);

    emit Swept(_token, _to, amount);
  }

  /// @dev pause the contract
  function pause() external onlyRole(PAUSER) {
    _pause();
  }

  /// @dev unpause the contract
  function unpause() external onlyRole(MANAGER) {
    _unpause();
  }

  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}
}
