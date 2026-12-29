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
 *      Derived from LendingRewardsDistributorV2, with these differences:
 *      - one deadline (`claimDeadline`) for the whole contract; it can only be moved later
 *      - no withdrawal by any role before `claimDeadline`; after it, the remainder goes to a fixed treasury
 *      - the ledger (merkle root) is set by MANAGER, with the per-token total it pays out,
 *        and can only take effect when the contract holds enough of every token
 *      Upgradeable (UUPS) by DEFAULT_ADMIN_ROLE. An upgrade can override every rule above,
 *      so that role must be held by a timelock.
 *      One contract serves one batch. A second batch gets its own deployment.
 *      Fee-on-transfer and rebasing tokens are not supported; use WBNB for native BNB.
 */
contract SunsetClaim is AccessControlEnumerableUpgradeable, PausableUpgradeable, UUPSUpgradeable {
  using SafeERC20 for IERC20;

  bytes32 public constant MANAGER = keccak256("MANAGER");
  bytes32 public constant PAUSER = keccak256("PAUSER");

  /// @dev the only address that can receive what is left after `claimDeadline`
  address public treasury;

  /// @dev delay between proposing a ledger and it taking effect
  uint256 public waitingPeriod;

  /// @dev last moment a claim is accepted
  uint256 public claimDeadline;

  /// @dev current merkle root
  bytes32 public merkleRoot;

  /// @dev the next merkle root to be set
  bytes32 public pendingMerkleRoot;

  /// @dev time the pending merkle root was set; max uint when there is none
  uint256 public lastSetTime;

  /// @dev tokens the current ledger pays out
  mapping(address => bool) public tokens;

  /// @dev token => total amount the current ledger pays out
  mapping(address => uint256) public totalAllocated;

  /// @dev token => total amount already paid out
  mapping(address => uint256) public totalClaimed;

  /// @dev userAddress => token => total claimed amount
  mapping(address => mapping(address => uint256)) public claimed;

  address[] private pendingTokens;
  uint256[] private pendingAllocated;

  event Claimed(address indexed account, address indexed token, uint256 amount, uint256 totalAmount);
  event SetPendingMerkleRoot(bytes32 merkleRoot, address[] tokens, uint256[] allocated, uint256 lastSetTime);
  event AcceptMerkleRoot(bytes32 merkleRoot, uint256 acceptedTime);
  event ClaimDeadlineExtended(uint256 claimDeadline);
  event Swept(address indexed token, uint256 amount);

  /// @custom:oz-upgrades-unsafe-allow constructor
  constructor() {
    _disableInitializers();
  }

  /**
   * @param _admin Address of the admin (role admin and upgrades; must be a timelock)
   * @param _manager Address of the manager
   * @param _pauser Address of the pauser
   * @param _treasury Address that receives the remainder after `_claimDeadline`
   * @param _claimDeadline Last moment a claim is accepted
   * @param _waitingPeriod Delay between proposing a ledger and accepting it
   */
  function initialize(
    address _admin,
    address _manager,
    address _pauser,
    address _treasury,
    uint256 _claimDeadline,
    uint256 _waitingPeriod
  ) external initializer {
    require(_admin != address(0), "Invalid admin address");
    require(_manager != address(0), "Invalid manager address");
    require(_pauser != address(0), "Invalid pauser address");
    require(_treasury != address(0), "Invalid treasury address");
    require(_waitingPeriod >= 6 hours && _waitingPeriod <= 7 days, "Invalid waiting period");
    require(_claimDeadline > block.timestamp + _waitingPeriod, "Invalid claim deadline");

    __Pausable_init();
    __AccessControl_init();
    __UUPSUpgradeable_init();

    treasury = _treasury;
    claimDeadline = _claimDeadline;
    waitingPeriod = _waitingPeriod;
    lastSetTime = type(uint256).max;

    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    _grantRole(MANAGER, _manager);
    _grantRole(PAUSER, _pauser);
  }

  /**
   * @dev Batch claim. Can be called by anyone as long as proof is valid.
   * @param _accounts Addresses of the accounts
   * @param _tokens Addresses of the tokens to claim
   * @param _totalAmounts Total amounts of tokens owed to the accounts
   * @param _proofs Merkle proofs of the claims
   */
  function batchClaim(
    address[] memory _accounts,
    address[] memory _tokens,
    uint256[] memory _totalAmounts,
    bytes32[][] memory _proofs
  ) external {
    require(
      _accounts.length == _tokens.length &&
        _accounts.length == _totalAmounts.length &&
        _accounts.length == _proofs.length,
      "Invalid input lengths"
    );

    for (uint256 i = 0; i < _tokens.length; i++) {
      claim(_accounts[i], _tokens[i], _totalAmounts[i], _proofs[i]);
    }
  }

  /**
   * @dev Claim. Can be called by anyone as long as proof is valid; the token always goes to `_account`.
   * @param _account Address of the account
   * @param _token Address of the token to claim
   * @param _totalAmount Total amount of token owed to the account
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

    uint256 amount = _totalAmount - claimedAmount;
    uint256 newTotalClaimed = totalClaimed[_token] + amount;
    // a ledger can never pay out more than the total it was accepted with
    require(newTotalClaimed <= totalAllocated[_token], "Exceeds allocation");

    claimed[_account][_token] = _totalAmount;
    totalClaimed[_token] = newTotalClaimed;

    IERC20(_token).safeTransfer(_account, amount);

    emit Claimed(_account, _token, amount, _totalAmount);
  }

  /**
   * @dev Propose a ledger. It replaces the current one when accepted.
   * @param _merkleRoot Merkle root of the ledger
   * @param _tokens Every token the ledger pays out
   * @param _allocated Sum of all leaves of each token (cumulative, includes what was already claimed)
   */
  function setPendingMerkleRoot(
    bytes32 _merkleRoot,
    address[] calldata _tokens,
    uint256[] calldata _allocated
  ) external onlyRole(MANAGER) whenNotPaused {
    require(block.timestamp + waitingPeriod < claimDeadline, "Too late");
    require(
      _merkleRoot != bytes32(0) && _merkleRoot != merkleRoot && lastSetTime == type(uint256).max,
      "Invalid new merkle root"
    );
    require(_tokens.length > 0 && _tokens.length == _allocated.length, "Invalid input lengths");

    for (uint256 i = 0; i < _tokens.length; i++) {
      require(_tokens[i] != address(0), "Invalid token address");
      for (uint256 j = 0; j < i; j++) {
        require(_tokens[j] != _tokens[i], "Duplicate token");
      }
    }

    pendingMerkleRoot = _merkleRoot;
    pendingTokens = _tokens;
    pendingAllocated = _allocated;
    lastSetTime = block.timestamp;

    emit SetPendingMerkleRoot(_merkleRoot, _tokens, _allocated, lastSetTime);
  }

  /// @dev Accept the pending ledger after the waiting period. Every token must be fully funded.
  /// @param _oldTokens Tokens of the current ledger that the pending one no longer pays out
  function acceptMerkleRoot(address[] calldata _oldTokens) external onlyRole(MANAGER) whenNotPaused {
    require(pendingMerkleRoot != bytes32(0), "Invalid pending merkle root");
    require(block.timestamp >= lastSetTime + waitingPeriod, "Not ready to accept");
    require(block.timestamp < claimDeadline, "Claim ended");

    for (uint256 i = 0; i < _oldTokens.length; i++) {
      tokens[_oldTokens[i]] = false;
      totalAllocated[_oldTokens[i]] = totalClaimed[_oldTokens[i]];
    }

    for (uint256 i = 0; i < pendingTokens.length; i++) {
      address token = pendingTokens[i];
      uint256 allocated = pendingAllocated[i];
      uint256 paid = totalClaimed[token];
      require(allocated >= paid, "Allocation below claimed");
      require(IERC20(token).balanceOf(address(this)) >= allocated - paid, "Insufficient funding");

      tokens[token] = true;
      totalAllocated[token] = allocated;
    }

    merkleRoot = pendingMerkleRoot;
    _clearPending();

    emit AcceptMerkleRoot(merkleRoot, block.timestamp);
  }

  /// @dev Revoke the pending ledger. PAUSER can do it too, so a wrong ledger can be stopped quickly.
  function revokePendingMerkleRoot() external {
    require(hasRole(MANAGER, msg.sender) || hasRole(PAUSER, msg.sender), "Not allowed");
    require(pendingMerkleRoot != bytes32(0), "Pending merkle root is zero");

    _clearPending();

    emit SetPendingMerkleRoot(bytes32(0), new address[](0), new uint256[](0), lastSetTime);
  }

  /// @dev Move the deadline later, e.g. to give back time lost to a pause. It can never move earlier.
  /// @param _claimDeadline New deadline
  function extendClaimDeadline(uint256 _claimDeadline) external onlyRole(MANAGER) {
    require(_claimDeadline > claimDeadline, "Invalid claim deadline");
    claimDeadline = _claimDeadline;

    emit ClaimDeadlineExtended(_claimDeadline);
  }

  /// @dev After the deadline, send everything left of a token to the treasury.
  /// @param _token Address of the token to sweep
  function sweep(address _token) external onlyRole(MANAGER) {
    require(block.timestamp > claimDeadline, "Claim not ended");

    uint256 amount = IERC20(_token).balanceOf(address(this));
    IERC20(_token).safeTransfer(treasury, amount);

    emit Swept(_token, amount);
  }

  /// @dev pending ledger, for off-chain verification during the waiting period
  function getPendingAllocation() external view returns (address[] memory, uint256[] memory) {
    return (pendingTokens, pendingAllocated);
  }

  /// @dev pause the contract
  function pause() external onlyRole(PAUSER) {
    _pause();
  }

  /// @dev unpause the contract
  function unpause() external onlyRole(MANAGER) {
    _unpause();
  }

  function _clearPending() private {
    pendingMerkleRoot = bytes32(0);
    delete pendingTokens;
    delete pendingAllocated;
    lastSetTime = type(uint256).max;
  }

  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}
}
