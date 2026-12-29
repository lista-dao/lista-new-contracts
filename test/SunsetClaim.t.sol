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
  address pauser = makeAddr("pauser");
  address treasury = makeAddr("treasury");
  address alice = makeAddr("alice");
  address bob = makeAddr("bob");
  address carol = makeAddr("carol");
  address stranger = makeAddr("stranger");

  uint256 constant WAITING_PERIOD = 1 days;
  uint256 claimDeadline;

  // ledger 1: alice 100 A, bob 50 A, alice 30 B, carol 20 A
  uint256 constant ALLOC_A = 170 ether;
  uint256 constant ALLOC_B = 30 ether;

  bytes32[4] leaves;
  bytes32 root;

  function setUp() public {
    tokenA = new MockERC20("tokenA", "A");
    tokenB = new MockERC20("tokenB", "B");

    claimDeadline = block.timestamp + 90 days;
    impl = new SunsetClaim();
    sunset = _deploy(admin, manager, pauser, treasury, claimDeadline, WAITING_PERIOD);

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
    address _pauser,
    address _treasury,
    uint256 _claimDeadline,
    uint256 _waitingPeriod
  ) internal returns (SunsetClaim) {
    ERC1967Proxy proxy = new ERC1967Proxy(
      address(impl),
      abi.encodeCall(SunsetClaim.initialize, (_admin, _manager, _pauser, _treasury, _claimDeadline, _waitingPeriod))
    );
    return SunsetClaim(address(proxy));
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

  function _tokens() internal view returns (address[] memory t) {
    t = new address[](2);
    t[0] = address(tokenA);
    t[1] = address(tokenB);
  }

  function _allocated(uint256 a, uint256 b) internal pure returns (uint256[] memory x) {
    x = new uint256[](2);
    x[0] = a;
    x[1] = b;
  }

  function _fund(uint256 a, uint256 b) internal {
    tokenA.mint(address(sunset), a);
    tokenB.mint(address(sunset), b);
  }

  /// @dev fund, propose, wait and accept ledger 1
  function _activate() internal {
    _fund(ALLOC_A, ALLOC_B);
    vm.startPrank(manager);
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));
    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot(new address[](0));
    vm.stopPrank();
  }

  function _expectUnauthorized(address account, bytes32 role) internal {
    vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
  }

  /* ---------------------------- initialize ---------------------------- */

  function test_setUp() public view {
    assertEq(treasury, sunset.treasury());
    assertEq(claimDeadline, sunset.claimDeadline());
    assertEq(WAITING_PERIOD, sunset.waitingPeriod());
    assertEq(type(uint256).max, sunset.lastSetTime());
    assertEq(bytes32(0), sunset.merkleRoot());
    assertEq(bytes32(0), sunset.pendingMerkleRoot());

    assertTrue(sunset.hasRole(sunset.DEFAULT_ADMIN_ROLE(), admin));
    assertTrue(sunset.hasRole(sunset.MANAGER(), manager));
    assertTrue(sunset.hasRole(sunset.PAUSER(), pauser));
  }

  function test_initialize_reverts() public {
    uint256 deadline = block.timestamp + 90 days;

    vm.expectRevert("Invalid admin address");
    _deploy(address(0), manager, pauser, treasury, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid manager address");
    _deploy(admin, address(0), pauser, treasury, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid pauser address");
    _deploy(admin, manager, address(0), treasury, deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid treasury address");
    _deploy(admin, manager, pauser, address(0), deadline, WAITING_PERIOD);

    vm.expectRevert("Invalid waiting period");
    _deploy(admin, manager, pauser, treasury, deadline, 6 hours - 1);

    vm.expectRevert("Invalid waiting period");
    _deploy(admin, manager, pauser, treasury, deadline, 7 days + 1);

    vm.expectRevert("Invalid claim deadline");
    _deploy(admin, manager, pauser, treasury, block.timestamp + WAITING_PERIOD, WAITING_PERIOD);
  }

  /* ---------------------------- ledger ---------------------------- */

  function test_setPendingMerkleRoot() public {
    vm.prank(manager);
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));

    assertEq(root, sunset.pendingMerkleRoot());
    assertEq(block.timestamp, sunset.lastSetTime());
    assertEq(bytes32(0), sunset.merkleRoot());

    (address[] memory t, uint256[] memory x) = sunset.getPendingAllocation();
    assertEq(2, t.length);
    assertEq(address(tokenA), t[0]);
    assertEq(address(tokenB), t[1]);
    assertEq(ALLOC_A, x[0]);
    assertEq(ALLOC_B, x[1]);

    // nothing is claimable before the ledger is accepted
    assertFalse(sunset.tokens(address(tokenA)));
    vm.expectRevert("Invalid merkle root");
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));
  }

  function test_setPendingMerkleRoot_reverts() public {
    address[] memory t = _tokens();
    uint256[] memory x = _allocated(ALLOC_A, ALLOC_B);

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.setPendingMerkleRoot(root, t, x);

    // the pauser cannot propose a ledger either
    _expectUnauthorized(pauser, sunset.MANAGER());
    vm.prank(pauser);
    sunset.setPendingMerkleRoot(root, t, x);

    vm.startPrank(manager);

    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(bytes32(0), t, x);

    vm.expectRevert("Invalid input lengths");
    sunset.setPendingMerkleRoot(root, new address[](0), new uint256[](0));

    vm.expectRevert("Invalid input lengths");
    sunset.setPendingMerkleRoot(root, t, new uint256[](1));

    address[] memory zero = _tokens();
    zero[1] = address(0);
    vm.expectRevert("Invalid token address");
    sunset.setPendingMerkleRoot(root, zero, x);

    address[] memory dup = _tokens();
    dup[1] = address(tokenA);
    vm.expectRevert("Duplicate token");
    sunset.setPendingMerkleRoot(root, dup, x);

    sunset.setPendingMerkleRoot(root, t, x); // success

    // only one pending ledger at a time
    vm.expectRevert("Invalid new merkle root");
    sunset.setPendingMerkleRoot(bytes32(uint256(1)), t, x);

    vm.stopPrank();
  }

  function test_setPendingMerkleRoot_tooLate() public {
    // a ledger that could not be accepted before the deadline is refused
    vm.warp(claimDeadline - WAITING_PERIOD);
    vm.prank(manager);
    vm.expectRevert("Too late");
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));
  }

  function test_acceptMerkleRoot() public {
    address[] memory none = new address[](0);

    vm.startPrank(manager);
    vm.expectRevert("Invalid pending merkle root");
    sunset.acceptMerkleRoot(none);

    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));

    vm.expectRevert("Not ready to accept");
    sunset.acceptMerkleRoot(none);

    skip(WAITING_PERIOD);
    vm.stopPrank();

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.acceptMerkleRoot(none);

    // not funded at all
    vm.prank(manager);
    vm.expectRevert("Insufficient funding");
    sunset.acceptMerkleRoot(none);

    // one token short by 1 wei
    _fund(ALLOC_A, ALLOC_B - 1);
    vm.prank(manager);
    vm.expectRevert("Insufficient funding");
    sunset.acceptMerkleRoot(none);

    tokenB.mint(address(sunset), 1);
    vm.prank(manager);
    sunset.acceptMerkleRoot(none); // success

    assertEq(root, sunset.merkleRoot());
    assertEq(bytes32(0), sunset.pendingMerkleRoot());
    assertEq(type(uint256).max, sunset.lastSetTime());
    assertTrue(sunset.tokens(address(tokenA)));
    assertTrue(sunset.tokens(address(tokenB)));
    assertEq(ALLOC_A, sunset.totalAllocated(address(tokenA)));
    assertEq(ALLOC_B, sunset.totalAllocated(address(tokenB)));

    (address[] memory t, uint256[] memory x) = sunset.getPendingAllocation();
    assertEq(0, t.length);
    assertEq(0, x.length);
  }

  function test_revokePendingMerkleRoot() public {
    vm.prank(manager);
    vm.expectRevert("Pending merkle root is zero");
    sunset.revokePendingMerkleRoot();

    vm.prank(manager);
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));

    vm.prank(stranger);
    vm.expectRevert("Not allowed");
    sunset.revokePendingMerkleRoot();

    // the pauser can stop a wrong ledger
    vm.prank(pauser);
    sunset.revokePendingMerkleRoot();
    assertEq(bytes32(0), sunset.pendingMerkleRoot());
    assertEq(type(uint256).max, sunset.lastSetTime());

    // a revoked ledger cannot be accepted, and a new one can be proposed
    _fund(ALLOC_A, ALLOC_B);
    skip(WAITING_PERIOD);
    vm.startPrank(manager);
    vm.expectRevert("Invalid pending merkle root");
    sunset.acceptMerkleRoot(new address[](0));

    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));
    sunset.revokePendingMerkleRoot(); // the manager can revoke too
    assertEq(bytes32(0), sunset.pendingMerkleRoot());
    vm.stopPrank();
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
    assertEq(100 ether, sunset.totalClaimed(address(tokenA)));
    assertEq(ALLOC_A - 100 ether, tokenA.balanceOf(address(sunset)));

    // no double claim
    vm.expectRevert("Invalid total amount");
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));

    assertEq(30 ether, tokenB.balanceOf(alice));
    assertEq(50 ether, tokenA.balanceOf(bob));
    assertEq(20 ether, tokenA.balanceOf(carol));
    assertEq(ALLOC_A, sunset.totalClaimed(address(tokenA)));
    assertEq(ALLOC_B, sunset.totalClaimed(address(tokenB)));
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

  function test_batchClaim() public {
    _activate();

    address[] memory accounts = new address[](2);
    address[] memory tokens = new address[](2);
    uint256[] memory amounts = new uint256[](2);
    bytes32[][] memory proofs = new bytes32[][](2);

    accounts[0] = alice;
    tokens[0] = address(tokenA);
    amounts[0] = 100 ether;
    proofs[0] = _proof(leaves, 0);

    accounts[1] = alice;
    tokens[1] = address(tokenB);
    amounts[1] = 30 ether;
    proofs[1] = _proof(leaves, 2);

    vm.expectRevert("Invalid input lengths");
    sunset.batchClaim(accounts, tokens, new uint256[](1), proofs);

    sunset.batchClaim(accounts, tokens, amounts, proofs);

    assertEq(100 ether, tokenA.balanceOf(alice));
    assertEq(30 ether, tokenB.balanceOf(alice));
  }

  function test_claim_exceedsAllocation() public {
    // the declared total of token A is 20 short of the sum of its leaves
    uint256 declared = ALLOC_A - 20 ether;
    _fund(ALLOC_A, ALLOC_B);
    vm.startPrank(manager);
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(declared, ALLOC_B));
    skip(WAITING_PERIOD);
    sunset.acceptMerkleRoot(new address[](0));
    vm.stopPrank();

    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));

    // the contract still holds 20 A, but the ledger may not pay more than it declared
    assertEq(20 ether, tokenA.balanceOf(address(sunset)));
    vm.expectRevert("Exceeds allocation");
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves, 3));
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
    sunset.sweep(address(tokenA));
  }

  function test_sweep() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    // nobody can take funds out before the deadline
    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(tokenA));

    vm.warp(claimDeadline);
    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(tokenA));

    vm.warp(claimDeadline + 1);

    _expectUnauthorized(stranger, sunset.MANAGER());
    vm.prank(stranger);
    sunset.sweep(address(tokenA));

    _expectUnauthorized(admin, sunset.MANAGER());
    vm.prank(admin);
    sunset.sweep(address(tokenA));

    vm.startPrank(manager);
    sunset.sweep(address(tokenA));
    sunset.sweep(address(tokenB));
    vm.stopPrank();

    // the remainder goes to the treasury, not to the caller
    assertEq(ALLOC_A - 100 ether, tokenA.balanceOf(treasury));
    assertEq(ALLOC_B, tokenB.balanceOf(treasury));
    assertEq(0, tokenA.balanceOf(manager));
    assertEq(0, tokenA.balanceOf(address(sunset)));
    assertEq(0, tokenB.balanceOf(address(sunset)));
  }

  function test_sweep_tokenOutsideLedger() public {
    // a token sent by mistake is stuck until the deadline, then recoverable to the treasury
    MockERC20 other = new MockERC20("other", "O");
    other.mint(address(sunset), 5 ether);

    vm.prank(manager);
    vm.expectRevert("Claim not ended");
    sunset.sweep(address(other));

    vm.warp(claimDeadline + 1);
    vm.prank(manager);
    sunset.sweep(address(other));
    assertEq(5 ether, other.balanceOf(treasury));
  }

  /* ---------------------------- replacing the ledger ---------------------------- */

  function test_replaceLedger() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    // ledger 2 raises alice to 150 A and bob to 60 A (cumulative), adds stranger, drops token B
    bytes32[4] memory leaves2;
    leaves2[0] = _leaf(alice, address(tokenA), 150 ether);
    leaves2[1] = _leaf(bob, address(tokenA), 60 ether);
    leaves2[2] = _leaf(stranger, address(tokenA), 1 ether);
    leaves2[3] = leaves[3];
    bytes32 root2 = _root(leaves2);
    uint256 allocA2 = 231 ether;

    address[] memory t = new address[](1);
    t[0] = address(tokenA);
    uint256[] memory x = new uint256[](1);
    x[0] = allocA2;
    address[] memory old = new address[](1);
    old[0] = address(tokenB);

    vm.startPrank(manager);
    sunset.setPendingMerkleRoot(root2, t, x);
    skip(WAITING_PERIOD);

    // 70 A left in the contract, 131 A still owed under ledger 2
    vm.expectRevert("Insufficient funding");
    sunset.acceptMerkleRoot(old);
    vm.stopPrank();

    tokenA.mint(address(sunset), 61 ether);
    vm.prank(manager);
    sunset.acceptMerkleRoot(old);

    assertEq(root2, sunset.merkleRoot());
    assertEq(allocA2, sunset.totalAllocated(address(tokenA)));
    assertFalse(sunset.tokens(address(tokenB)));
    assertEq(0, sunset.totalAllocated(address(tokenB)));

    // the old ledger's proofs are dead
    vm.expectRevert("Invalid proof");
    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    vm.expectRevert("Token not supported");
    sunset.claim(alice, address(tokenB), 30 ether, _proof(leaves, 2));

    // alice only gets the difference
    sunset.claim(alice, address(tokenA), 150 ether, _proof(leaves2, 0));
    assertEq(150 ether, tokenA.balanceOf(alice));
    assertEq(150 ether, sunset.totalClaimed(address(tokenA)));

    sunset.claim(bob, address(tokenA), 60 ether, _proof(leaves2, 1));
    sunset.claim(stranger, address(tokenA), 1 ether, _proof(leaves2, 2));
    sunset.claim(carol, address(tokenA), 20 ether, _proof(leaves2, 3));
    assertEq(0, tokenA.balanceOf(address(sunset)));

    // token B dropped from the ledger stays in the contract until the deadline
    assertEq(ALLOC_B, tokenB.balanceOf(address(sunset)));
  }

  function test_replaceLedger_allocationBelowClaimed() public {
    _activate();
    sunset.claim(alice, address(tokenA), 100 ether, _proof(leaves, 0));

    vm.startPrank(manager);
    sunset.setPendingMerkleRoot(bytes32(uint256(1)), _tokens(), _allocated(99 ether, ALLOC_B));
    skip(WAITING_PERIOD);
    vm.expectRevert("Allocation below claimed");
    sunset.acceptMerkleRoot(new address[](0));
    vm.stopPrank();
  }

  function test_acceptMerkleRoot_afterDeadline() public {
    _fund(ALLOC_A, ALLOC_B);
    vm.prank(manager);
    sunset.setPendingMerkleRoot(root, _tokens(), _allocated(ALLOC_A, ALLOC_B));

    vm.warp(claimDeadline);
    vm.prank(manager);
    vm.expectRevert("Claim ended");
    sunset.acceptMerkleRoot(new address[](0));
  }

  /* ---------------------------- roles ---------------------------- */

  function test_adminCannotMoveFunds() public {
    _activate();

    // the admin only manages roles; every fund-moving call needs MANAGER
    vm.startPrank(admin);
    _expectUnauthorized(admin, sunset.MANAGER());
    sunset.extendClaimDeadline(claimDeadline + 1);
    _expectUnauthorized(admin, sunset.MANAGER());
    sunset.setPendingMerkleRoot(bytes32(uint256(1)), _tokens(), _allocated(ALLOC_A, ALLOC_B));
    _expectUnauthorized(admin, sunset.PAUSER());
    sunset.pause();
    vm.stopPrank();
  }

  /* ---------------------------- upgrade ---------------------------- */

  function test_initialize_onlyOnce() public {
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    sunset.initialize(admin, manager, pauser, treasury, claimDeadline, WAITING_PERIOD);

    // the implementation itself can never be initialized
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    impl.initialize(admin, manager, pauser, treasury, claimDeadline, WAITING_PERIOD);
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
    assertEq(treasury, sunset.treasury());
    assertEq(claimDeadline, sunset.claimDeadline());
    assertEq(WAITING_PERIOD, sunset.waitingPeriod());
    assertEq(100 ether, sunset.claimed(alice, address(tokenA)));
    assertEq(100 ether, sunset.totalClaimed(address(tokenA)));

    sunset.claim(bob, address(tokenA), 50 ether, _proof(leaves, 1));
    assertEq(50 ether, tokenA.balanceOf(bob));
  }
}
