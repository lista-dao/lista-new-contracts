// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { AccessControlEnumerableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { ISurfinAdapter } from "./interface/ISurfinAdapter.sol";

/**
 * @title CreditFundBase
 * @notice Shared base for the Surfin flex/locked earn pools.
 *
 * Design follows lista-new-contracts/src/rwa/RWAEarnPool.sol:
 *  - deposits transfer funds straight to the adapter (pool keeps only accounting);
 *  - withdrawals go through a daily batch queue that the adapter repays via
 *    `finishWithdraw`, then users `claimWithdraw`;
 *  - interest is booked separately from principal: principal is claimed as batch
 *    withdrawals here, while interest is distributed off-pool via the cumulative
 *    Merkle `InterestDistributor`.
 *
 * Principal bookkeeping differs between products (1:1 LP for flex, positions for
 * locked) so `totalPrincipal` and the deposit/withdraw entrypoints are left to
 * the child contract; everything shared lives here.
 */
abstract contract CreditFundBase is
  UUPSUpgradeable,
  AccessControlEnumerableUpgradeable,
  PausableUpgradeable,
  ReentrancyGuardUpgradeable
{
  using SafeERC20 for IERC20;

  /* STRUCTS */
  // batchId: batch the request belongs to
  // withdrawTime: timestamp of the request
  // amount: principal payout to release
  // cohortId: source cohort for locked withdrawals (0 for flex, which has no cohorts)
  struct WithdrawalRequest {
    uint256 batchId;
    uint256 withdrawTime;
    uint256 amount;
    uint256 cohortId;
  }

  /* VARIABLES */
  // asset token address (USDT)
  address public asset;
  // adapter address (holds the funds, drives the pool)
  address public adapter;
  // pool display name / symbol, read through name() / symbol() so an ERC20 share can
  // override the getters
  string internal _poolName;
  string internal _poolSymbol;

  // user => withdrawal requests
  mapping(address => WithdrawalRequest[]) internal userWithdrawalRequests;
  // batch id => total withdraw amount in the batch
  mapping(uint256 => uint256) public totalWithdrawAmountInBatch;
  // amount received from adapter but not yet assigned to a confirmed batch
  uint256 public withdrawQuota;
  // current (open) batch id
  uint256 public currentBatchId;
  // last confirmed batch id
  uint256 public confirmedBatchId;
  // last epoch day a batch was opened
  uint256 public lastDay;
  // total principal requested for withdraw but not yet claimed
  uint256 public totalPendingWithdraw;

  // per-address per-day submitted withdraw amount, 0 disables the limit
  uint256 public dailyLimit;
  // epoch day => user => submitted amount
  mapping(uint256 => mapping(address => uint256)) public dailySubmitted;

  // minimum deposit amount, in asset units
  uint256 public minDeposit;
  // minimum withdraw amount, in asset units; a below-minimum request is only allowed
  // when it drains the caller's whole balance/position (dust exit). 0 disables it.
  uint256 public minWithdraw;
  // when true, blocks new deposits and locked early redemptions (wind-down / stress
  // mode); normal & matured withdrawals and claims stay open
  bool public depositPaused;

  // principal belonging to batches already confirmed but not yet claimed. Splits
  // `totalPendingWithdraw` into its two halves:
  //     totalPendingWithdraw = unconfirmed obligation + totalConfirmedUnclaimed
  // Only the unconfirmed half still needs cash from the adapter — the confirmed half is
  // already sitting in this contract and must not license further quota. Declared last
  // (rather than next to totalPendingWithdraw) so no existing storage slot shifts; one
  // slot is taken from __gap below.
  uint256 public totalConfirmedUnclaimed;

  /* CONSTANTS */
  bytes32 public constant MANAGER = keccak256("MANAGER");
  bytes32 public constant PAUSER = keccak256("PAUSER");
  bytes32 public constant BOT = keccak256("BOT");
  uint256 public constant PRECISION = 1 ether;

  /* EVENTS */
  event Deposit(address indexed user, uint256 amount);
  event RequestWithdraw(address indexed owner, address indexed receiver, uint256 batchId, uint256 amount);
  event FinishWithdraw(uint256 batchId, uint256 amount);
  event ClaimWithdrawal(address indexed user, uint256 idx, uint256 amount);
  event SetMinDeposit(uint256 minDeposit);
  event SetMinWithdraw(uint256 minWithdraw);
  event SetDailyLimit(uint256 dailyLimit);
  event SetAdapter(address adapter);
  event SetDepositPaused(bool paused);
  event EmergencyWithdraw(address indexed token, address indexed receiver, uint256 amount);

  /* INITIALIZER */
  function __CreditFundBase_init(
    address _admin,
    address _manager,
    address _pauser,
    address _bot,
    address _asset,
    address _adapter,
    string memory _name,
    string memory _symbol
  ) internal onlyInitializing {
    require(_admin != address(0), "admin is zero address");
    require(_manager != address(0), "manager is zero address");
    require(_pauser != address(0), "pauser is zero address");
    require(_bot != address(0), "bot is zero address");
    require(_asset != address(0), "asset is zero address");
    require(_adapter != address(0), "adapter is zero address");
    require(bytes(_name).length > 0, "name is empty");
    require(bytes(_symbol).length > 0, "symbol is empty");

    __AccessControlEnumerable_init();
    __Pausable_init();
    __ReentrancyGuard_init();

    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    _grantRole(MANAGER, _manager);
    _grantRole(PAUSER, _pauser);
    _grantRole(BOT, _bot);
    // BOT is granted and revoked by MANAGER
    _setRoleAdmin(BOT, MANAGER);

    asset = _asset;
    adapter = _adapter;
    _poolName = _name;
    _poolSymbol = _symbol;
  }

  /* MODIFIERS */
  /// @dev gate for entry-side ops (deposits, locked early-redeem) during a wind-down
  modifier whenDepositNotPaused() {
    require(!depositPaused, "deposit paused");
    _;
  }

  /* ABSTRACT */
  /// @dev total user principal booked in the pool
  function totalPrincipal() public view virtual returns (uint256);

  /// @dev whether `_adapter` lists this pool in the slot that repays and reserves for it
  function _inAdapterSlot(address _adapter) internal view virtual returns (bool);

  /* ADAPTER-DRIVEN FUNCTIONS */
  /**
   * @dev repay the batch withdraw queue. Only the adapter can call.
   * @param amount asset amount transferred in to cover pending batches (0 allowed to just tick batches)
   */
  function finishWithdraw(uint256 amount) external nonReentrant {
    require(msg.sender == adapter, "only adapter can call");

    if (amount > 0) {
      IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
      withdrawQuota += amount;
      // Cap the received cash at the obligation the adapter still owes cash for, so it
      // cannot over-push funds (relocating its floor/buffer) into the pool.
      //
      // The bound is the UNCONFIRMED obligation, not totalPendingWithdraw: a confirmed
      // batch's cash already sits in this contract, so counting it here would license a
      // second, unbacked helping of quota.
      //
      // Checked only on funding pushes (amount > 0); a 0-amount tick can always advance
      // batches.
      require(withdrawQuota <= _unconfirmedObligation(), "quota exceeds pending");
    }

    _confirmBatches();
  }

  /**
   * @dev principal the adapter still has to send cash for: every queued request minus the
   *      ones whose batch is already confirmed (whose payout is funded and waiting here).
   *      Non-negative by construction — totalConfirmedUnclaimed only ever moves in lockstep
   *      with a subset of totalPendingWithdraw — so the subtraction reverting would itself
   *      signal broken accounting.
   */
  function _unconfirmedObligation() internal view returns (uint256) {
    return totalPendingWithdraw - totalConfirmedUnclaimed;
  }

  /**
   * @dev confirm as many batches as the quota can fully cover, in order. Shared by
   *      finishWithdraw and adminTopUp so the two can never drift apart on the
   *      totalConfirmedUnclaimed bookkeeping.
   */
  function _confirmBatches() internal {
    for (uint256 i = confirmedBatchId + 1; i <= currentBatchId; i++) {
      uint256 withdrawAmount = totalWithdrawAmountInBatch[i];
      if (withdrawAmount > withdrawQuota) {
        break;
      }
      confirmedBatchId = i;
      withdrawQuota -= withdrawAmount;
      // the batch's payout is now funded and parked here awaiting claims: it leaves the
      // unconfirmed obligation (which shrinks by the same amount the quota just did, so
      // `withdrawQuota <= _unconfirmedObligation()` is preserved) and becomes claimable.
      totalConfirmedUnclaimed += withdrawAmount;
      emit FinishWithdraw(i, withdrawAmount);
    }
  }

  /* USER FUNCTIONS */
  /**
   * @dev claim principal of a confirmed withdrawal request.
   *      Restricted to the request owner (or a BOT) to prevent third-party
   *      front-running that mutates array indices via swap-and-pop.
   * @param user the owner of the request
   * @param idx the index of the request
   */
  function claimWithdraw(address user, uint256 idx, uint256 expectedAmount) external whenNotPaused nonReentrant {
    require(msg.sender == user || hasRole(BOT, msg.sender), "not authorized");
    uint256 amount = _consumeConfirmedWithdraw(user, idx, expectedAmount);
    IERC20(asset).safeTransfer(user, amount);

    emit ClaimWithdrawal(user, idx, amount);
  }

  /* VIEWS */
  function getUserWithdrawalRequests(address user) external view returns (WithdrawalRequest[] memory) {
    return userWithdrawalRequests[user];
  }

  function name() public view virtual returns (string memory) {
    return _poolName;
  }

  function symbol() public view virtual returns (string memory) {
    return _poolSymbol;
  }

  /// @dev mirror the underlying asset's decimals so the 1:1 LP renders correctly
  ///      on each chain (BSC USDT 18, ETH USDT 6).
  function decimals() public view virtual returns (uint8) {
    return IERC20Metadata(asset).decimals();
  }

  /* MANAGER FUNCTIONS */
  function setMinDeposit(uint256 _minDeposit) external onlyRole(MANAGER) {
    require(minDeposit != _minDeposit, "same minDeposit");
    minDeposit = _minDeposit;
    emit SetMinDeposit(_minDeposit);
  }

  /**
   * @dev the floor and the cap have to leave a usable window between them.
   *      Configured independently they could cross — minWithdraw 500 against a
   *      dailyLimit of 100 leaves a holder of 1,000 with no legal amount at all: 500
   *      breaks the cap, 100 breaks the floor, and 1,000 breaks the cap too. The dust
   *      exit does not save them either, since draining the balance also exceeds the
   *      cap. Either limit may still be 0 (disabled) independently.
   */
  function setMinWithdraw(uint256 _minWithdraw) external onlyRole(MANAGER) {
    require(minWithdraw != _minWithdraw, "same minWithdraw");
    require(_minWithdraw == 0 || dailyLimit == 0 || _minWithdraw <= dailyLimit, "min above daily limit");
    minWithdraw = _minWithdraw;
    emit SetMinWithdraw(_minWithdraw);
  }

  /// @dev see setMinWithdraw for why the two are checked against each other.
  function setDailyLimit(uint256 _dailyLimit) external onlyRole(MANAGER) {
    require(dailyLimit != _dailyLimit, "same dailyLimit");
    require(_dailyLimit == 0 || minWithdraw == 0 || minWithdraw <= _dailyLimit, "daily limit below min");
    dailyLimit = _dailyLimit;
    emit SetDailyLimit(_dailyLimit);
  }

  function setDepositPaused(bool _paused) external onlyRole(MANAGER) {
    require(depositPaused != _paused, "same status");
    depositPaused = _paused;
    emit SetDepositPaused(_paused);
  }

  /// @dev deploy-time rewire only. Deposits forward to whichever adapter is current, so
  ///      repointing a pool with books leaves the backing at the old address.
  function setAdapter(address _adapter) external onlyRole(DEFAULT_ADMIN_ROLE) {
    require(_adapter != address(0), "adapter is zero address");
    require(_adapter != adapter, "same adapter");
    require(totalPrincipal() == 0 && totalPendingWithdraw == 0 && withdrawQuota == 0, "pool has live accounting");
    require(ISurfinAdapter(_adapter).asset() == asset, "adapter asset mismatch");
    require(_inAdapterSlot(_adapter), "adapter slot mismatch");
    adapter = _adapter;
    emit SetAdapter(_adapter);
  }

  /// @dev Sets MANAGER as the admin of the BOT role. Callable by DEFAULT_ADMIN_ROLE.
  function setBotRoleAdmin() external onlyRole(DEFAULT_ADMIN_ROLE) {
    _setRoleAdmin(BOT, MANAGER);
  }

  function pause() external onlyRole(PAUSER) {
    _pause();
  }

  function unpause() external onlyRole(MANAGER) {
    _unpause();
  }

  /**
   * @dev emergency token rescue. Interest/withdraw funds live in the pool, so
   *      restrict to admin.
   */
  function emergencyWithdraw(address token, uint256 amount, address receiver) external onlyRole(DEFAULT_ADMIN_ROLE) {
    require(token != address(this), "cannot rescue own token");
    require(amount > 0, "amount is zero");
    require(receiver != address(0), "receiver is zero address");
    IERC20(token).safeTransfer(receiver, amount);
    emit EmergencyWithdraw(token, receiver, amount);
  }

  /**
   * @dev admin injects funds to cover a shortfall when the fund is impaired, bypassing
   *      the funding cap so the queued batches can still confirm.
   */
  function adminTopUp(uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
    require(amount > 0, "amount is zero");
    IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
    withdrawQuota += amount;

    _confirmBatches();
  }

  /* INTERNAL HELPERS */
  /// @dev deposits go to `adapter`, so it must be the one that repays and reserves for this
  ///      pool; also covers an adapter set at initialize, which `setAdapter` never saw
  function _checkAdapterSlot() internal view {
    require(_inAdapterSlot(adapter), "adapter slot mismatch");
  }

  /**
   * @dev enqueue a withdrawal request into the current/open batch.
   * @param receiver the receiver of the payout
   * @param amount the principal payout to queue
   * @param cohortId source cohort for locked withdrawals (0 for flex, which has no cohorts)
   */
  function _enqueueWithdraw(address receiver, uint256 amount, uint256 cohortId) internal returns (uint256 batchId) {
    // open a new batch on a new day, or when the current batch is already confirmed
    uint256 day = block.timestamp / 1 days;
    if (day > lastDay) {
      lastDay = day;
      ++currentBatchId;
    } else if (currentBatchId == confirmedBatchId) {
      ++currentBatchId;
    }
    batchId = currentBatchId;

    userWithdrawalRequests[receiver].push(
      WithdrawalRequest({ batchId: batchId, amount: amount, withdrawTime: block.timestamp, cohortId: cohortId })
    );
    totalWithdrawAmountInBatch[batchId] += amount;
    totalPendingWithdraw += amount;
  }

  /**
   * @dev consume a confirmed (already-funded) withdrawal request: remove it and
   *      decrement the pending total, returning its amount. Shared by claimWithdraw
   *      (pays the user) and the locked pool's reinvest (rolls the funded principal
   *      into a new term). The caller moves the cash after this returns.
   */
  function _consumeConfirmedWithdraw(
    address user,
    uint256 idx,
    uint256 expectedAmount
  ) internal returns (uint256 amount) {
    WithdrawalRequest[] storage reqs = userWithdrawalRequests[user];
    require(idx < reqs.length, "invalid index");

    WithdrawalRequest memory req = reqs[idx];
    require(req.amount == expectedAmount, "amount mismatch");
    require(req.batchId <= confirmedBatchId, "not able to claim yet");

    // swap-pop remove
    reqs[idx] = reqs[reqs.length - 1];
    reqs.pop();

    // Both halves shrink together: the payout was funded when its batch confirmed, so it
    // leaves the queue and the confirmed-unclaimed book at once. The unconfirmed
    // obligation is unchanged, so no quota can be orphaned here.
    totalPendingWithdraw -= req.amount;
    totalConfirmedUnclaimed -= req.amount;
    amount = req.amount;
  }

  /// @dev check and consume the per-address daily submit limit. Counts submissions per
  ///      day rather than net position, and a consumed allowance is never returned.
  function _consumeDailyLimit(address user, uint256 amount) internal {
    if (dailyLimit > 0) {
      uint256 day = block.timestamp / 1 days;
      require(dailySubmitted[day][user] + amount <= dailyLimit, "exceeds daily limit");
      dailySubmitted[day][user] += amount;
    }
  }

  /**
   * @dev enforce the minimum-withdraw floor with a dust exit: a sub-minimum request is
   *      only allowed when it drains the caller's whole remaining balance/position, so
   *      a below-minimum remainder can never get stranded. A queued request cannot be
   *      reversed, so the live balance is a sound measure of what is left.
   * @param user the caller whose position is being drained
   * @param queued the payout that will enter the settlement queue — what the floor
   *        measures, since an early-redeem penalty makes it smaller than `redeemed`
   * @param redeemed the principal leaving the balance/position — what the dust exit
   *        measures, since a penalized payout can never equal the position
   * @param remaining the caller's full withdrawable balance/position principal
   */
  function _checkMinWithdraw(address user, uint256 queued, uint256 redeemed, uint256 remaining) internal view {
    if (minWithdraw > 0 && queued < minWithdraw) {
      require(redeemed == remaining, "below min withdraw");
    }
  }

  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

  // reserve storage for future upgrades
  uint256[46] private __gap;
}
