// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import { MockERC20 } from "../src/mock/MockERC20.sol";
import { SunsetClaim } from "../src/SunsetClaim.sol";

contract SunsetClaimTest is Test {
  MockERC20 tokenA;
  MockERC20 tokenB;
  SunsetClaim impl;
  SunsetClaim sunset;

  address admin = makeAddr("admin");
  address manager = makeAddr("manager");
  address bot = makeAddr("bot");
  address pauser = makeAddr("pauser");
  address receiver = makeAddr("receiver");
  address alice = makeAddr("alice");
  address bob = makeAddr("bob");
  address carol = makeAddr("carol");
  address stranger = makeAddr("stranger");

  uint256 constant WAITING_PERIOD = 1 days;
  uint256 claimDeadline;

  // ledger 1: alice 100 A, bob 50 A, alice 30 B, carol 20 A
  uint256 constant TOTAL_A = 170 ether;
  uint256 constant TOTAL_B = 30 ether;

  bytes32[4] leaves;
  bytes32 root;

  function setUp() public {
    tokenA = new MockERC20("tokenA", "A");
    tokenB = new MockERC20("tokenB", "B");

    claimDeadline = block.timestamp + 90 days;
    impl = new SunsetClaim();
    sunset = _deploy(admin, manager, bot, pauser, claimDeadline, WAITING_PERIOD);
    _whitelist(address(tokenA), true);
    _whitelist(address(tokenB), true);

    leaves[0] = _leaf(alice, address(tokenA), 100 ether);
    leaves[1] = _leaf(bob, address(tokenA), 50 ether);
    leaves[2] = _leaf(alice, address(tokenB), 30 ether);
    leaves[3] = _leaf(carol, address(tokenA), 20 ether);
    root = _root(leaves);
  }

  /* ---------------------------- helpers ---------------------------- */

  function _deploy(
    address _admin,
    address _manager,
    address _bot,
    address _pauser,
    uint256 _claimDeadline,
    uint256 _waitingPeriod
  ) internal returns (SunsetClaim) {
    ERC1967Proxy proxy = new ERC1967Proxy(
      address(impl),
      abi.encodeCall(SunsetClaim.initialize, (_admin, _manager, _bot, _pauser, _claimDeadline, _waitingPeriod))
    );
    return SunsetClaim(address(proxy));
  }

  function _whitelist(address token, bool on) internal {
    address[] memory t = new address[](1);
    bool[] memory w = new bool[](1);
    t[0] = token;
    w[0] = on;
    vm.prank(manager);
    sunset.setTokenWhitelist(t, w);
  }

  function _leaf(address account, address token, uint256 totalAmount) internal view returns (bytes32) {
    return keccak256(abi.encode(block.chainid, address(sunset), sunset.claim.selector, account, token, totalAmount));
  }

  function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
    return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
  }

  function _root(bytes32[4] memory l) internal pure returns (bytes32) {
    return _hashPair(_hashPair(l[0], l[1]), _hashPair(l[2], l[3]));
  }

  function _proof(bytes32[4] memory l, uint256 index) internal pure returns (bytes32[] memory proof) {
    proof = new bytes32[](2);
    proof[0] = l[index ^ 1];
    proof[1] = index < 2 ? _hashPair(l[2], l[3]) : _hashPair(l[0], l[1]);
  }

  function _fund(uint256 a, uint256 b) internal {
    tokenA.mint(address(sunset), a);
    tokenB.mint(address(sunset), b);
  }

  /// @dev fund the contract, then have the bot set and accept ledger 1
  function _activate() internal {
    _fund(TOTAL_A, TOTAL_B);
    vm.startPrank(bot);
    sunset.setPendingMerkleRoot(root);
    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot();
    vm.stopPrank();
  }

  function _expectUnauthorized(address account, bytes32 role) internal {
    vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
  }

  /* ---------------------------- initialize ---------------------------- */

  function test_setUp() public view {
    assertEq(claimDeadline, sunset.claimDeadline());
    assertEq(WAITING_PERIOD, sunset.waitingPeriod());
    assertEq(type(uint256).max, sunset.lastSetTime());
    assertEq(bytes32(0), sunset.merkleRoot());
    assertEq(bytes32(0), sunset.pendingMerkleRoot());

    assertTrue(sunset.hasRole(sunset.DEFAULT_ADMIN_ROLE(), admin));
    assertTrue(sunset.hasRole(sunset.MANAGER(), manager));
    assertTrue(sunset.hasRole(sunset.BOT(), bot));
    assertTrue(sunset.hasRole(sunset.PAUSER(), pauser));
    assertEq(sunset.MANAGER(), sunset.getRoleAdmin(sunset.BOT()));
  }

  function test_initialize_reverts() public {
    uint256 deadline = block.timestamp + 90 days;

    vm.expectRevert("Invalid admin address");
    _deploy(address(0), manager, bot, pauser, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid manager address");
    _deploy(admin, address(0), bot, pauser, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid bot address");
    _deploy(admin, manager, address(0), pauser, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid pauser address");
    _deploy(admin, manager, bot, address(0), deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid waiting period");
    _deploy(admin, manager, bot, pauser, deadline, 6 hours - 1);

    vm.expectRevert("Invalid waiting period");
    _deploy(admin, manager, bot, pauser, deadline, 7 days + 1);

    vm.expectRevert("Invalid claim deadline");
    _deploy(admin, manager, bot, pauser, block.timestamp + WAITING_PERIOD, WAITING_PERIOD);

    vm.expectRevert("Invalid claim deadline");
    _deploy(admin, manager, bot, pauser, block.timestamp + 4 * 365 days + 1, WAITING_PERIOD);
  }

  function test_initialize_onlyOnce() public {
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    sunset.initialize(admin, manager, bot, pauser, claimDeadline, WAITING_PERIOD);

    // the implementation itself can never be initialized
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    impl.initialize(admin, manager, bot, pauser, claimDeadline, WAITING_PERIOD);
  }

  /* ---------------------------- merkle root ---------------------------- */

  function test_pendingMerkleRoot() public {
    vm.startPrank(bot);
    vm.expectRevert("Invalid pending merkle root");
    sunset.acceptMerkleRoot();

    sunset.setPendingMerkleRoot(root); // success

    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(root); // revert on duplicate

    assertEq(root, sunset.pendingMerkleRoot());
    assertEq(block.timestamp, sunset.lastSetTime());
    assertEq(bytes32(0), sunset.merkleRoot());

    // nothing is claimable before the merkle root is accepted
    vm.expectRevert("Invalid merkle root");
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    vm.expectRevert("Not ready to accept");
    sunset.acceptMerkleRoot();

    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot(); // success
    vm.stopPrank();

    assertEq(bytes32(0), sunset.pendingMerkleRoot());
    assertEq(type(uint256).max, sunset.lastSetTime());
    assertEq(root, sunset.merkleRoot());
  }

  function test_setPendingMerkleRoot_reverts() public {
    _expectUnauthorized(stranger, sunset.BOT());
    vm.prank(stranger);
    sunset.setPendingMerkleRoot(root);

    _expectUnauthorized(pauser, sunset.BOT());
    vm.prank(pauser);
    sunset.setPendingMerkleRoot(root);

    vm.startPrank(bot);

    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(bytes32(0));

    sunset.setPendingMerkleRoot(root);

    // only one pending merkle root at a time
    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(bytes32(uint256(1)));

    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot();

    // the current merkle root cannot be set again
    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(root);

    vm.stopPrank();
  }

  function test_acceptMerkleRoot_unauthorized() public {
    vm.prank(bot);
    sunset.setPendingMerkleRoot(root);
    skip(WAITING_PERIOD);

    _expectUnauthorized(stranger, sunset.BOT());
    vm.prank(stranger);
    sunset.acceptMerkleRoot();

    _expectUnauthorized(pauser, sunset.BOT());
    vm.prank(pauser);
    sunset.acceptMerkleRoot();
  }

  function test_revokePendingMerkleRoot() public {
    vm.prank(manager);
    vm.expectRevert("Pending merkle root is zero");
    sunset.revokePendingMerkleRoot();

    vm.prank(bot);
    sunset.setPendingMerkleRoot(root);

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.revokePendingMerkleRoot();

    _expectUnauthorized(pauser, sunset.MANAGER());
    vm.prank(pauser);
    sunset.revokePendingMerkleRoot();

    _expectUnauthorized(bot, sunset.MANAGER());
    vm.prank(bot);
    sunset.revokePendingMerkleRoot();

    vm.prank(manager);
    sunset.revokePendingMerkleRoot();
    assertEq(bytes32(0), sunset.pendingMerkleRoot());
    assertEq(type(uint256).max, sunset.lastSetTime());

    // a revoked merkle root cannot be accepted, and it can be set again
    skip(WAITING_PERIOD);
    vm.startPrank(bot);
    vm.expectRevert("Invalid pending merkle root");
    sunset.acceptMerkleRoot();

    sunset.setPendingMerkleRoot(root);
    assertEq(root, sunset.pendingMerkleRoot());
    vm.stopPrank();
  }

  /* ---------------------------- token whitelist ---------------------------- */

  function test_setTokenWhitelist() public {
    assertTrue(sunset.tokens(address(tokenA)));
    assertTrue(sunset.tokens(address(tokenB)));

    MockERC20 other = new MockERC20("other", "O");
    address[] memory t = new address[](2);
    bool[] memory w = new bool[](2);
    t[0] = address(other);
    w[0] = true;
    t[1] = address(tokenB);
    w[1] = false;

    _expectUnauthorized(bot, sunset.MANAGER());
    vm.prank(bot);
    sunset.setTokenWhitelist(t, w);

    _expectUnauthorized(admin, sunset.MANAGER());
    vm.prank(admin);
    sunset.setTokenWhitelist(t, w);

    vm.startPrank(manager);

    vm.expectRevert("Invalid input lengths");
    sunset.setTokenWhitelist(t, new bool[](1));

    vm.expectRevert("Invalid token address");
    sunset.setTokenWhitelist(new address[](1), new bool[](1));

    sunset.setTokenWhitelist(t, w);
    vm.stopPrank();

    assertTrue(sunset.tokens(address(other)));
    assertFalse(sunset.tokens(address(tokenB)));
    assertTrue(sunset.tokens(address(tokenA)));
  }

  function test_setTokenWhitelist_removedTokenStopsClaims() public {
    _activate();

    _whitelist(address(tokenB), false);

    vm.expectRevert("Token not supported");
    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));

    // the other token is unaffected
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    // whitelisting it again reopens the claim
    _whitelist(address(tokenB), true);
    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));
    assertEq(30 ether, tokenB.balanceOf(alice));
  }

  /* ---------------------------- claim ---------------------------- */

  function test_claim() public {
    _activate();

    // anyone can trigger the claim; the token goes to the account in the ledger
    vm.prank(stranger);
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    assertEq(100 ether, tokenA.balanceOf(alice));
    assertEq(0, tokenA.balanceOf(stranger));
    assertEq(100 ether, sunset.claimed(alice, address(tokenA)));
    assertEq(TOTAL_A - 100 ether, tokenA.balanceOf(address(sunset)));

    // no double claim
    vm.expectRevert("Invalid total amount");
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));

    assertEq(30 ether, tokenB.balanceOf(alice));
    assertEq(50 ether, tokenA.balanceOf(bob));
    assertEq(20 ether, tokenA.balanceOf(carol));
    assertEq(0, tokenA.balanceOf(address(sunset)));
    assertEq(0, tokenB.balanceOf(address(sunset)));
  }

  function test_claim_reverts() public {
    _activate();

    // wrong amount
    vm.expectRevert("Invalid proof");
    sunset.claim(alice, address(tokenA), 101 ether, _proof(leaves, 0));

    // someone else's proof
    vm.expectRevert("Invalid proof");
    sunset.claim(stranger, address(tokenA), 100 ether, _proof(leaves, 0));

    // right account and amount, wrong token
    vm.expectRevert("Invalid proof");
    sunset.claim(alice, address(tokenB), 100 ether, _proof(leaves, 0));

    MockERC20 other = new MockERC20("other", "O");
    vm.expectRevert("Token not supported");
    sunset.claim(alice, address(other), 100 ether, _proof(leaves, 0));

    vm.expectRevert("Invalid total amount");
    sunset.claim(alice, address(tokenA), 0, _proof(leaves, 0));
  }

  function test_claim_underfunded() public {
    // the contract does not check its balance against the ledger: a short balance fails at transfer
    _fund(TOTAL_A - 20 ether, TOTAL_B);
    vm.startPrank(bot);
    sunset.setPendingMerkleRoot(root);
    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot();
    vm.stopPrank();

    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));

    vm.expectRevert();
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));
    assertEq(0, sunset.claimed(carol, address(tokenA)));

    // once topped up, the same claim goes through
    tokenA.mint(address(sunset), 20 ether);
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));
    assertEq(20 ether, tokenA.balanceOf(carol));
  }

  function test_claim_paused() public {
    _activate();

    _expectUnauthorized(manager, sunset.PAUSER());
    vm.prank(manager);
    sunset.pause();

    vm.prank(pauser);
    sunset.pause();

    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    _expectUnauthorized(pauser, sunset.MANAGER());
    vm.prank(pauser);
    sunset.unpause();

    vm.prank(manager);
    sunset.unpause();

    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));
    assertEq(100 ether, tokenA.balanceOf(alice));
  }

  /* ---------------------------- batch claim ---------------------------- */

  function _aliceBatch()
    internal
    view
    returns (
      address[] memory accounts,
      address[] memory tokens,
      uint256[] memory amounts,
      bytes32[][] memory proofs
    )
  {
    accounts = new address[](2);
    tokens = new address[](2);
    amounts = new uint256[](2);
    proofs = new bytes32[][](2);

    accounts[0] = alice;
    tokens[0] = address(tokenA);
    amounts[0] = 100 ether;
    proofs[0] = _proof(leaves, 0);

    accounts[1] = alice;
    tokens[1] = address(tokenB);
    amounts[1] = 30 ether;
    proofs[1] = _proof(leaves, 2);
  }

  function test_batchClaim() public {
    _activate();
    (
      address[] memory accounts,
      address[] memory tokens,
      uint256[] memory amounts,
      bytes32[][] memory proofs
    ) = _aliceBatch();

    vm.expectRevert("Invalid input lengths");
    sunset.batchClaim(accounts, tokens, new uint256[](1), proofs);

    sunset.batchClaim(accounts, tokens, amounts, proofs);

    assertEq(100 ether, tokenA.balanceOf(alice));
    assertEq(30 ether, tokenB.balanceOf(alice));
  }

  function test_batchClaim_skipsSettledItems() public {
    _activate();
    (
      address[] memory accounts,
      address[] memory tokens,
      uint256[] memory amounts,
      bytes32[][] memory proofs
    ) = _aliceBatch();

    // someone settles the first item before the batch lands
    vm.prank(stranger);
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    sunset.batchClaim(accounts, tokens, amounts, proofs);

    assertEq(100 ether, tokenA.balanceOf(alice));
    assertEq(30 ether, tokenB.balanceOf(alice));

    // a total below what was claimed is still rejected
    amounts[0] = 99 ether;
    vm.expectRevert("Invalid total amount");
    sunset.batchClaim(accounts, tokens, amounts, proofs);
  }

  function test_batchClaim_paused() public {
    _activate();
    (
      address[] memory accounts,
      address[] memory tokens,
      uint256[] memory amounts,
      bytes32[][] memory proofs
    ) = _aliceBatch();

    vm.prank(pauser);
    sunset.pause();

    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    sunset.batchClaim(accounts, tokens, amounts, proofs);
  }

  /* ---------------------------- deadline ---------------------------- */

  function test_claim_deadline() public {
    _activate();

    // the deadline itself is still claimable
    vm.warp(claimDeadline);
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    vm.warp(claimDeadline + 1);
    vm.expectRevert("Claim ended");
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
  }

  function test_extendClaimDeadline() public {
    _activate();

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.extendClaimDeadline(claimDeadline + 30 days);

    _expectUnauthorized(bot, sunset.MANAGER());
    vm.prank(bot);
    sunset.extendClaimDeadline(claimDeadline + 30 days);

    vm.startPrank(manager);

    // never earlier, never the same
    vm.expectRevert("Invalid claim deadline");
    sunset.extendClaimDeadline(claimDeadline - 1);
    vm.expectRevert("Invalid claim deadline");
    sunset.extendClaimDeadline(claimDeadline);

    sunset.extendClaimDeadline(claimDeadline + 30 days);
    assertEq(claimDeadline + 30 days, sunset.claimDeadline());
    vm.stopPrank();

    // claimable past the old deadline, and no sweep yet
    vm.warp(claimDeadline + 1);
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(tokenA), receiver);
  }

  function test_extendClaimDeadline_bounds() public {
    vm.startPrank(manager);

    vm.expectRevert("Invalid claim deadline");
    sunset.extendClaimDeadline(block.timestamp + 4 * 365 days + 1);

    sunset.extendClaimDeadline(block.timestamp + 4 * 365 days);
    assertEq(block.timestamp + 4 * 365 days, sunset.claimDeadline());

    vm.stopPrank();
  }

  function test_extendClaimDeadline_afterDeadline() public {
    _activate();

    vm.warp(claimDeadline + 1);
    vm.startPrank(manager);
    sunset.sweep(address(tokenA), receiver);

    // a swept contract cannot be reopened
    vm.expectRevert("Claim ended");
    sunset.extendClaimDeadline(claimDeadline + 30 days);
    vm.stopPrank();
  }

  /* ---------------------------- sweep ---------------------------- */

  function test_sweep() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    // nobody can take funds out before the deadline
    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(tokenA), receiver);

    vm.warp(claimDeadline);
    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(tokenA), receiver);

    vm.warp(claimDeadline + 1);

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.sweep(address(tokenA), receiver);

    _expectUnauthorized(admin, sunset.MANAGER());
    vm.prank(admin);
    sunset.sweep(address(tokenA), receiver);

    _expectUnauthorized(bot, sunset.MANAGER());
    vm.prank(bot);
    sunset.sweep(address(tokenA), receiver);

    vm.startPrank(manager);

    vm.expectRevert("Invalid receiver address");
    sunset.sweep(address(tokenA), address(0));

    sunset.sweep(address(tokenA), receiver);
    sunset.sweep(address(tokenB), receiver);
    vm.stopPrank();

    // the remainder goes to the given receiver, not to the caller
    assertEq(TOTAL_A - 100 ether, tokenA.balanceOf(receiver));
    assertEq(TOTAL_B, tokenB.balanceOf(receiver));
    assertEq(0, tokenA.balanceOf(manager));
    assertEq(0, tokenA.balanceOf(address(sunset)));
    assertEq(0, tokenB.balanceOf(address(sunset)));
  }

  function test_sweep_tokenOutsideWhitelist() public {
    // a token sent by mistake is stuck until the deadline, then recoverable
    MockERC20 other = new MockERC20("other", "O");
    other.mint(address(sunset), 5 ether);

    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(other), receiver);

    vm.warp(claimDeadline + 1);
    vm.prank(manager);
    sunset.sweep(address(other), receiver);
    assertEq(5 ether, other.balanceOf(receiver));
  }

  /* ---------------------------- replacing the merkle root ---------------------------- */

  function test_replaceMerkleRoot() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    // ledger 2 raises alice to 150 A and bob to 60 A (cumulative) and adds stranger
    bytes32[4] memory leaves2;
    leaves2[0] = _leaf(alice, address(tokenA), 150 ether);
    leaves2[1] = _leaf(bob, address(tokenA), 60 ether);
    leaves2[2] = _leaf(stranger, address(tokenA), 1 ether);
    leaves2[3] = leaves[3];
    bytes32 root2 = _root(leaves2);
    tokenA.mint(address(sunset), 61 ether);

    vm.startPrank(bot);
    sunset.setPendingMerkleRoot(root2);

    // the current merkle root stays in force during the waiting period
    vm.stopPrank();
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));

    skip(WAITING_PERIOD);
    vm.prank(bot);
    sunset.acceptMerkleRoot();
    assertEq(root2, sunset.merkleRoot());

    // the old merkle root's proofs are dead
    vm.expectRevert("Invalid proof");
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    vm.expectRevert("Invalid proof");
    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));

    // alice only gets the difference
    sunset.claim(alice, address(tokenA), 150 ether, _proof(leaves2, 0));
    assertEq(150 ether, tokenA.balanceOf(alice));

    sunset.claim(bob, address(tokenA), 60 ether, _proof(leaves2, 1));
    sunset.claim(stranger, address(tokenA), 1 ether, _proof(leaves2, 2));
    assertEq(0, tokenA.balanceOf(address(sunset)));

    // carol was paid under ledger 1 and has nothing more to claim
    vm.expectRevert("Invalid total amount");
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves2, 3));
  }

  function test_replaceMerkleRoot_whilePaused() public {
    _activate();

    // ledger 1 is found to be wrong: alice should get 80 A, not 100
    vm.prank(pauser);
    sunset.pause();

    bytes32[4] memory leaves2 = [_leaf(alice, address(tokenA), 80 ether), leaves[1], leaves[2], leaves[3]];
    bytes32 root2 = _root(leaves2);

    // the manager replaces it without ever reopening claims under ledger 1
    vm.startPrank(manager);
    sunset.setPendingMerkleRoot(root2);
    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot();
    vm.stopPrank();

    assertTrue(sunset.paused());
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    sunset.claim(alice, address(tokenA), 80 ether, _proof(leaves2, 0));

    vm.prank(manager);
    sunset.unpause();

    vm.expectRevert("Invalid proof");
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    sunset.claim(alice, address(tokenA), 80 ether, _proof(leaves2, 0));
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves2, 1));
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves2, 3));
    assertEq(80 ether, tokenA.balanceOf(alice));
    assertEq(20 ether, tokenA.balanceOf(address(sunset)));
  }

  /* ---------------------------- bot ---------------------------- */

  function test_bot_blockedWhilePaused() public {
    vm.prank(pauser);
    sunset.pause();

    // a paused contract takes no merkle root from the bot
    vm.prank(bot);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    sunset.setPendingMerkleRoot(root);

    vm.prank(manager);
    sunset.unpause();

    vm.prank(bot);
    sunset.setPendingMerkleRoot(root);
    skip(WAITING_PERIOD);

    vm.prank(pauser);
    sunset.pause();

    // nor does it let the bot accept one it set earlier
    vm.prank(bot);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    sunset.acceptMerkleRoot();

    // the bot cannot lift the pause
    _expectUnauthorized(bot, sunset.MANAGER());
    vm.prank(bot);
    sunset.unpause();

    // the manager can still accept, or revoke, while paused
    vm.prank(manager);
    sunset.acceptMerkleRoot();
    assertEq(root, sunset.merkleRoot());
  }

  function test_bot_managedByManager() public {
    address newBot = makeAddr("newBot");
    // read up front: a call made between vm.prank and the pranked call would consume the prank
    bytes32 botRole = sunset.BOT();

    // the admin of the BOT role is MANAGER, not DEFAULT_ADMIN_ROLE
    _expectUnauthorized(admin, sunset.MANAGER());
    vm.prank(admin);
    sunset.grantRole(botRole, newBot);

    vm.startPrank(manager);
    sunset.revokeRole(botRole, bot);
    sunset.grantRole(botRole, newBot);
    vm.stopPrank();

    _expectUnauthorized(bot, botRole);
    vm.prank(bot);
    sunset.setPendingMerkleRoot(root);

    vm.prank(newBot);
    sunset.setPendingMerkleRoot(root);
    assertEq(root, sunset.pendingMerkleRoot());
  }

  /* ---------------------------- admin and upgrade ---------------------------- */

  function test_adminHasNoOperationalRole() public {
    _activate();

    // the admin manages roles and upgrades only
    vm.startPrank(admin);
    _expectUnauthorized(admin, sunset.MANAGER());
    sunset.extendClaimDeadline(claimDeadline + 1);
    _expectUnauthorized(admin, sunset.BOT());
    sunset.setPendingMerkleRoot(bytes32(uint256(1)));
    _expectUnauthorized(admin, sunset.PAUSER());
    sunset.pause();
    vm.stopPrank();
  }

  function test_upgrade() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    SunsetClaim newImpl = new SunsetClaim();

    _expectUnauthorized(manager, sunset.DEFAULT_ADMIN_ROLE());
    vm.prank(manager);
    sunset.upgradeToAndCall(address(newImpl), "");

    _expectUnauthorized(stranger, sunset.DEFAULT_ADMIN_ROLE());
    vm.prank(stranger);
    sunset.upgradeToAndCall(address(newImpl), "");

    vm.prank(admin);
    sunset.upgradeToAndCall(address(newImpl), "");

    // state survives the upgrade
    assertEq(root, sunset.merkleRoot());
    assertEq(claimDeadline, sunset.claimDeadline());
    assertEq(WAITING_PERIOD, sunset.waitingPeriod());
    assertTrue(sunset.tokens(address(tokenA)));
    assertEq(100 ether, sunset.claimed(alice, address(tokenA)));

    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    assertEq(50 ether, tokenA.balanceOf(bob));
  }
}
