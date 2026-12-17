// SPDX-License-Identifier: LGPL-3.0-only
/* solhint-disable one-contract-per-file */
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { GnosisSafeMock } from "./GnosisSafeMock.sol";
import { SafeGuard } from "../../src/safe/SafeGuard.sol";
import { Enum } from "../../src/safe/libraries/Enum.sol";

interface ITokenSel {
  function transfer(address, uint256) external;
  function approve(address, uint256) external;
  function transferFrom(address, address, uint256) external;
}

/// ERC20 allowance stub for the allowance-cap checks
contract AllowanceToken {
  mapping(address => mapping(address => uint256)) public allowance;

  function setAllowance(address owner, address spender, uint256 amount) external {
    allowance[owner][spender] = amount;
  }
}

/// Unit tests against GnosisSafeMock: the mock bumps its nonce and runs checkTransaction / checkAfterExecution, it does
/// not execute the call (`setEffect` stands in for what it changes). Guard configuration is applied by pranking as the
/// Safe. End-to-end behaviour is in SafeGuardFork.t.sol.
contract SGTest is Test {
  address constant MULTISEND_CALL_ONLY = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
  address constant MULTISEND = 0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761;
  address constant SENTINEL = address(0x1);

  GnosisSafeMock safe;
  SafeGuard guard;
  address auditorA = makeAddr("auditorA");
  address auditorB = makeAddr("auditorB");
  address auditorC = makeAddr("auditorC");
  address executor = makeAddr("executor");
  address token = makeAddr("token");
  address recipient = makeAddr("recipient");
  address target = makeAddr("target");
  address stranger = makeAddr("stranger");

  event TxAuthorized(address indexed account, bytes32 indexed safeTxHash, uint8 tier, bool emergency);

  struct STx {
    address to;
    uint256 value;
    bytes data;
    Enum.Operation op;
    uint256 safeTxGas;
    uint256 baseGas;
    uint256 gasPrice;
    address gasToken;
    address refundReceiver;
  }

  function setUp() public {
    vm.warp(1_700_000_000);
    address[] memory targets = new address[](1);
    targets[0] = MULTISEND_CALL_ONLY;
    guard = new SafeGuard(targets);
    safe = new GnosisSafeMock();
    safe.setGuard(address(guard));
    vm.startPrank(address(safe));
    guard.addAuditors(_list3(auditorA, auditorB, auditorC));
    guard.addExecutor(executor);
    guard.addRecipients(_list1(recipient));
    guard.setCap(token, 100);
    vm.stopPrank();
  }

  /* ============ helpers ============ */

  function _list1(address a) internal pure returns (address[] memory l) {
    l = new address[](1);
    l[0] = a;
  }

  function _list3(address a, address b, address c) internal pure returns (address[] memory l) {
    l = new address[](3);
    (l[0], l[1], l[2]) = (a, b, c);
  }

  function _tx(address to, bytes memory data) internal pure returns (STx memory t) {
    t.to = to;
    t.data = data;
  }

  function _transfer(address to, uint256 amt) internal view returns (STx memory) {
    return _tx(token, abi.encodeWithSignature("transfer(address,uint256)", to, amt));
  }

  function _self(bytes memory data) internal view returns (STx memory) {
    return _tx(address(safe), data);
  }

  function _onGuard(bytes memory data) internal view returns (STx memory) {
    return _tx(address(guard), data);
  }

  function _packed(address to, uint256 value, bytes memory data) internal pure returns (bytes memory) {
    return abi.encodePacked(uint8(0), to, value, data.length, data);
  }

  function _batch(bytes memory txs) internal pure returns (STx memory t) {
    t = _tx(MULTISEND_CALL_ONLY, abi.encodeWithSignature("multiSend(bytes)", txs));
    t.op = Enum.Operation.DelegateCall;
  }

  function _hash(STx memory t) internal view returns (bytes32) {
    return
      guard.encodeTransactionData(
        t.to,
        t.value,
        t.data,
        t.op,
        t.safeTxGas,
        t.baseGas,
        t.gasPrice,
        t.gasToken,
        t.refundReceiver,
        safe.nonce()
      );
  }

  function _addHash(address auditor, uint256 n, bytes32 h) internal {
    uint256[] memory ns = new uint256[](1);
    bytes32[] memory hs = new bytes32[](1);
    (ns[0], hs[0]) = (n, h);
    vm.prank(auditor);
    guard.addMessageHash(address(safe), ns, hs);
  }

  function _approve(address auditor, STx memory t) internal returns (bytes32 h) {
    h = _hash(t);
    _addHash(auditor, safe.nonce(), h);
  }

  function _approve2(STx memory t) internal returns (bytes32 h) {
    _approve(auditorA, t);
    h = _approve(auditorB, t);
  }

  function _execAs(address sender, STx memory t) internal {
    vm.prank(sender);
    safe.execTransaction(
      t.to,
      t.value,
      t.data,
      t.op,
      t.safeTxGas,
      t.baseGas,
      t.gasPrice,
      t.gasToken,
      t.refundReceiver,
      ""
    );
  }

  function _exec(STx memory t) internal {
    _execAs(executor, t);
  }

  function _execReverts(STx memory t, string memory err) internal {
    vm.expectRevert(bytes(err));
    _exec(t);
  }

  /// approve with 2 auditors, wait out the delay, and check the tier the guard assigns
  function _assertTier(STx memory t, uint8 tier, bool emergency) internal {
    bytes32 h = _approve2(t);
    vm.warp(block.timestamp + 1 days);
    vm.expectEmit(true, true, false, true, address(guard));
    emit TxAuthorized(address(safe), h, tier, emergency);
    _exec(t);
  }

  function _has(address[] memory l, address a) internal pure returns (bool) {
    for (uint256 i; i < l.length; i++) if (l[i] == a) return true;
    return false;
  }

  function _rule(uint8 tier, uint64 words) internal pure returns (SafeGuard.Rule memory r) {
    r.tier = tier;
    r.recipientWords = words;
  }

  function _amt(uint8 mode, uint8 word, uint8 inner) internal pure returns (SafeGuard.Amount memory a) {
    (a.mode, a.word, a.inner) = (mode, word, inner);
  }

  function _setRule(address to, bytes4 sel, SafeGuard.Rule memory r) internal {
    vm.prank(address(safe));
    guard.setRule(to, sel, r);
  }

  function _day() internal view returns (uint256) {
    return block.timestamp / 1 days;
  }

  /* ============ global checks ============ */

  function test_supportsInterface() public view {
    assertTrue(guard.supportsInterface(0xe6d7a83a));
    assertTrue(guard.supportsInterface(0x01ffc9a7));
    assertFalse(guard.supportsInterface(0xffffffff));
  }

  function test_notExecutor() public {
    STx memory t = _transfer(recipient, 1);
    _approve(auditorA, t);
    vm.expectRevert(bytes("SafeGuard: NotExecutor"));
    _execAs(stranger, t);
  }

  function test_emptyExecutorListAllowsAnyone() public {
    vm.prank(address(safe));
    guard.removeExecutor(executor);
    STx memory t = _transfer(recipient, 1);
    _approve(auditorA, t);
    _execAs(stranger, t);
  }

  function test_noRefund() public {
    STx memory t = _transfer(recipient, 1);
    t.gasPrice = 1;
    _approve2(t);
    vm.warp(block.timestamp + 1 days);
    _execReverts(t, "SafeGuard: NoRefund");
  }

  function test_delegateCallOnlyToAllowlist() public {
    STx memory t = _batch(_packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 1)));
    t.to = MULTISEND;
    _approve2(t);
    vm.warp(block.timestamp + 1 days);
    _execReverts(t, "SafeGuard: DelegateCallBlocked");

    STx memory plain = _tx(stranger, "");
    plain.op = Enum.Operation.DelegateCall;
    _execReverts(plain, "SafeGuard: DelegateCallBlocked");
  }

  function test_noAuditorsOnlyGlobalChecks() public {
    GnosisSafeMock other = new GnosisSafeMock();
    other.setGuard(address(guard));
    vm.prank(address(other));
    other.execTransaction(stranger, 1 ether, "", Enum.Operation.Call, 0, 0, 0, address(0), address(0), "");
    vm.expectRevert(bytes("SafeGuard: NoRefund"));
    other.execTransaction(address(other), 0, "", Enum.Operation.Call, 0, 0, 1, address(0), address(0), "");
  }

  /* ============ rejection ============ */

  function test_rejectionNeedsNoApproval() public {
    uint256 n = safe.nonce();
    _exec(_self(""));
    assertEq(safe.nonce(), n + 1);
  }

  function testFuzz_rejectionWithAnyFieldSetNeedsApproval(uint8 which, uint96 x) public {
    vm.assume(x != 0);
    STx memory t = _self("");
    which = which % 6;
    if (which == 0) t.value = x;
    else if (which == 1) t.data = hex"00";
    else if (which == 2) t.safeTxGas = x;
    else if (which == 3) t.baseGas = x;
    else if (which == 4) t.gasToken = address(uint160(x));
    else t.refundReceiver = address(uint160(x));
    _execReverts(t, "SafeGuard: NotApproved");
  }

  /* ============ transfers, recipients and caps ============ */

  function test_routineTransferWithinCap() public {
    STx memory t = _transfer(recipient, 60);
    bytes32 h = _approve(auditorA, t);
    uint8 routine = guard.ROUTINE();
    vm.expectEmit(true, true, false, true, address(guard));
    emit TxAuthorized(address(safe), h, routine, false);
    _exec(t);
    assertEq(guard.used(address(safe), token), 60);
  }

  function test_routineNeedsOneApproval() public {
    _execReverts(_transfer(recipient, 1), "SafeGuard: NotApproved");
  }

  function test_capIsCumulativePerDay() public {
    STx memory a = _transfer(recipient, 60);
    _approve(auditorA, a);
    _exec(a);

    STx memory b = _transfer(recipient, 50); // 110 > 100
    _approve(auditorA, b);
    _execReverts(b, "SafeGuard: Timelocked");

    vm.warp(block.timestamp + 1 days); // the cap frees up over 24h
    _exec(b);
  }

  /// audit MATH-005: no fresh cap at UTC midnight, it frees up linearly instead
  function test_capFreesUpOver24h() public {
    uint256 t0 = block.timestamp;
    STx memory a = _transfer(recipient, 100);
    _approve(auditorA, a);
    _exec(a);

    vm.warp((t0 / 1 days + 1) * 1 days); // just past UTC midnight
    STx memory b = _transfer(recipient, 50);
    _approve(auditorA, b);
    _execReverts(b, "SafeGuard: Timelocked");

    vm.warp(t0 + 12 hours);
    assertEq(guard.used(address(safe), token), 50);
    _exec(b);
    assertEq(guard.used(address(safe), token), 100);
  }

  function test_overCapToRecipient_delayOrTwoAuditors() public {
    STx memory t = _transfer(recipient, 150);
    _approve(auditorA, t);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days - 1);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1);
    _exec(t);

    STx memory e = _transfer(recipient, 150);
    _approve2(e);
    _exec(e); // emergency: no delay
  }

  function test_nonRecipientNeverEmergency() public {
    STx memory t = _transfer(stranger, 1);
    _approve2(t);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(t);
  }

  function test_approveZeroIsRoutine() public {
    STx memory t = _tx(token, abi.encodeWithSignature("approve(address,uint256)", stranger, 0));
    _approve(auditorA, t);
    _exec(t);
  }

  function test_approveMaxOverCapIsCriticalNotOverflow() public {
    AllowanceToken t = _spenderToken();
    _assertTier(_approveTx(t, spender, type(uint256).max), guard.CRITICAL(), true);
    _assertTier(_increaseTx(t, spender, type(uint256).max), guard.CRITICAL(), true);
  }

  function test_shortTokenCalldataNeverEmergency() public {
    // transfer / approve / transferFrom without their amount word (audit PATH-S08-002)
    bytes memory r = abi.encode(recipient);
    STx[] memory ts = new STx[](3);
    ts[0] = _tx(token, abi.encodePacked(ITokenSel.transfer.selector, r));
    ts[1] = _tx(token, abi.encodePacked(ITokenSel.approve.selector, r));
    ts[2] = _tx(token, abi.encodePacked(ITokenSel.transferFrom.selector, abi.encode(address(safe)), r));
    for (uint256 i; i < ts.length; i++) {
      _approve2(ts[i]);
      _execReverts(ts[i], "SafeGuard: Timelocked");
    }
  }

  function test_transferFromIntoSafeIsRoutine() public {
    STx memory t = _tx(token, abi.encodeWithSignature("transferFrom(address,address,uint256)", stranger, address(safe), 1e30));
    _approve(auditorA, t);
    _exec(t);
  }

  function test_nativeValueUsesNativeCap() public {
    STx memory t = _tx(recipient, "");
    t.value = 10;
    _assertTier(t, guard.CRITICAL(), true); // native cap is 0

    vm.prank(address(safe));
    guard.setCap(address(0), 100);
    STx memory u = _tx(recipient, "");
    u.value = 10;
    _approve(auditorA, u);
    _exec(u);
  }

  function test_unknownCallIsCritical() public {
    _assertTier(_tx(target, abi.encodeWithSignature("setOracle(address)", stranger)), guard.CRITICAL(), true);
  }

  function test_dirtyAddressReverts() public {
    STx memory t = _tx(token, abi.encodePacked(bytes4(0xa9059cbb), bytes32(uint256(1) << 200), uint256(1)));
    _approve(auditorA, t);
    _execReverts(t, "SafeGuard: DirtyAddress");
  }

  /* ============ allowlisted calls ============ */

  bytes4 constant WITHDRAW = bytes4(keccak256("withdraw(uint256,address)"));

  function _withdraw(address to) internal view returns (STx memory) {
    return _tx(target, abi.encodeWithSelector(WITHDRAW, uint256(5), to));
  }

  function test_routineRuleChecksRecipientParam() public {
    uint8 routine = guard.ROUTINE();
    vm.prank(address(safe));
    guard.setRule(target, WITHDRAW, _rule(routine, 2)); // word 1 = receiver

    STx memory ok = _withdraw(recipient);
    _approve(auditorA, ok);
    _exec(ok);

    STx memory self = _withdraw(address(safe));
    _approve(auditorA, self);
    _exec(self);

    _assertTier(_withdraw(stranger), guard.CRITICAL(), false);
  }

  function test_pauseRuleNeedsNoApproval() public {
    bytes4 pause = bytes4(keccak256("pause()"));
    uint8 tier = guard.PAUSE();
    vm.prank(address(safe));
    guard.setRule(target, pause, _rule(tier, 0));
    _exec(_tx(target, abi.encodeWithSelector(pause)));
  }

  function test_setRuleValidation() public {
    uint8 routine = guard.ROUTINE();
    vm.startPrank(address(safe));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("upgradeTo(address)")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("grantRole(bytes32,address)")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("unpause()")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("renounceOwnership()")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("changeProxyAdmin(address,address)")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: DeniedSelector"));
    guard.setRule(target, bytes4(keccak256("revokeRole(bytes32,address)")), _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: TokenSelector"));
    guard.setRule(target, ITokenSel.transfer.selector, _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: TokenSelector"));
    guard.setRule(target, ITokenSel.approve.selector, _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: InvalidTier"));
    guard.setRule(target, WITHDRAW, _rule(3, 0));
    vm.expectRevert(bytes("SafeGuard: InvalidTarget"));
    guard.setRule(address(safe), WITHDRAW, _rule(routine, 0));
    vm.expectRevert(bytes("SafeGuard: InvalidTarget"));
    guard.setRule(address(guard), WITHDRAW, _rule(routine, 0));
    vm.stopPrank();
  }

  /* ============ Safe self-calls ============ */

  function _removeOwner(uint256 threshold) internal view returns (STx memory) {
    return _self(abi.encodeWithSignature("removeOwner(address,address,uint256)", SENTINEL, stranger, threshold));
  }

  function test_removeOwnerKeepingThresholdIsEmergencyEligible() public {
    STx memory t = _removeOwner(2);
    _approve2(t);
    _exec(t); // same block
  }

  function test_removeOwnerLoweringThresholdIsConfig() public {
    _assertTier(_removeOwner(1), guard.CONFIG(), false);
  }

  function test_swapOwnerNeverEmergency() public {
    STx memory t = _self(abi.encodeWithSignature("swapOwner(address,address,address)", SENTINEL, stranger, target));
    _approve2(t);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(t);
  }

  function test_changeThreshold() public {
    _assertTier(_self(abi.encodeWithSignature("changeThreshold(uint256)", 3)), guard.CRITICAL(), true);
    _assertTier(_self(abi.encodeWithSignature("changeThreshold(uint256)", 1)), guard.CONFIG(), false);
  }

  function test_safeSettingsAreConfig() public {
    _assertTier(_self(abi.encodeWithSignature("setGuard(address)", address(0))), guard.CONFIG(), false);
    _assertTier(_self(abi.encodeWithSignature("enableModule(address)", stranger)), guard.CONFIG(), false);
    _assertTier(_self(abi.encodeWithSignature("setFallbackHandler(address)", stranger)), guard.CONFIG(), false);
    _assertTier(_self(abi.encodeWithSignature("addOwnerWithThreshold(address,uint256)", stranger, 2)), guard.CONFIG(), false);
  }

  /* ============ Config timing ============ */

  function test_configNeedsTwoAuditors() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    _approve(auditorA, t);
    vm.warp(block.timestamp + 3 days);
    _execReverts(t, "SafeGuard: NotApproved");
  }

  function test_configClockStartsAtSecondApproval() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    _approve(auditorA, t);
    vm.warp(block.timestamp + 23 hours);
    _approve(auditorB, t);
    vm.warp(block.timestamp + 23 hours);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 hours);
    _exec(t);
  }

  function test_configExpires() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    _approve2(t);
    vm.warp(block.timestamp + 7 days);
    _execReverts(t, "SafeGuard: Expired");
  }

  /* ============ guard list changes ============ */

  function test_guardListChangesAreConfig() public {
    uint8 config = guard.CONFIG();
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.addRecipients, (_list1(stranger)))), config, false);
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.addAuditor, (stranger))), config, false);
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.setRule, (target, WITHDRAW, _rule(2, 0)))), config, false);
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.setCap, (token, 99))), config, false);
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.removeRecipient, (recipient))), config, false);
    _assertTier(_onGuard(abi.encodeCall(SafeGuard.removeExecutor, (executor))), config, false);
    // a batch emptying the executor list is Config too
    vm.prank(address(safe));
    guard.addExecutor(stranger);
    bytes memory txs = abi.encodePacked(
      _packed(address(guard), 0, abi.encodeCall(SafeGuard.removeExecutor, (executor))),
      _packed(address(guard), 0, abi.encodeCall(SafeGuard.removeExecutor, (stranger)))
    );
    _assertTier(_batch(txs), config, false);
  }

  /* ============ batches ============ */

  function test_batchTakesStrictestTier() public {
    bytes memory txs = abi.encodePacked(
      _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 1)),
      _packed(address(safe), 0, abi.encodeWithSignature("setGuard(address)", address(0)))
    );
    _assertTier(_batch(txs), guard.CONFIG(), false);
  }

  function test_batchSumsCap() public {
    bytes memory one = _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 60));
    _assertTier(_batch(abi.encodePacked(one, one)), guard.CRITICAL(), true);
  }

  function test_batchWithinCapIsRoutine() public {
    bytes memory one = _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 40));
    STx memory t = _batch(abi.encodePacked(one, one));
    _approve(auditorA, t);
    _exec(t);
    assertEq(guard.used(address(safe), token), 80);
  }

  /// audit MATH-003: MultiSendCallOnly 1.3.0 / 1.4.1 really call address(0)
  function test_batchZeroTargetIsNotTheSafe() public {
    bytes memory removeOwner = abi.encodeWithSignature("removeOwner(address,address,uint256)", SENTINEL, stranger, 2);
    _assertTier(_batch(_packed(address(0), 0, removeOwner)), guard.CRITICAL(), true); // an unknown external call
    // value sent there is burnt: a native transfer to a non-recipient, never emergency
    vm.prank(address(safe));
    guard.setCap(address(0), 100);
    STx memory burn = _batch(_packed(address(0), 50, removeOwner));
    _approve2(burn);
    _execReverts(burn, "SafeGuard: Timelocked");
  }

  function test_batchInnerDelegateCallReverts() public {
    bytes memory inner = abi.encodePacked(uint8(1), token, uint256(0), uint256(0));
    STx memory t = _batch(inner);
    _approve2(t);
    _execReverts(t, "SafeGuard: InnerDelegateCall");
  }

  function test_batchMalformedReverts() public {
    bytes memory txs = _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 1));
    bytes memory cut = new bytes(txs.length - 1);
    for (uint256 i; i < cut.length; i++) cut[i] = txs[i];
    _execReverts(_batch(cut), "SafeGuard: BadBatch");

    STx memory notMs = _tx(MULTISEND_CALL_ONLY, abi.encodeWithSignature("foo(bytes)", txs));
    notMs.op = Enum.Operation.DelegateCall;
    _execReverts(notMs, "SafeGuard: NotMultiSend");
  }

  function test_batchOfPausesNeedsNoApproval() public {
    bytes4 pause = bytes4(keccak256("pause()"));
    uint8 tier = guard.PAUSE();
    vm.prank(address(safe));
    guard.setRule(target, pause, _rule(tier, 0));
    bytes memory p = _packed(target, 0, abi.encodeWithSelector(pause));
    _exec(_batch(abi.encodePacked(p, p)));
  }

  /* ============ approvals ============ */

  function test_onlyAuditorsApprove() public {
    vm.expectRevert(bytes("SafeGuard: NotAuditor"));
    _addHash(stranger, 0, keccak256("x"));
  }

  function test_addMessageHashValidation() public {
    _exec(_self("")); // nonce 1
    vm.expectRevert(bytes("SafeGuard: ZeroHash"));
    _addHash(auditorA, 1, bytes32(0));
    vm.expectRevert(bytes("SafeGuard: Nonce not valid"));
    _addHash(auditorA, 0, keccak256("x"));
    uint256[] memory ns = new uint256[](2);
    bytes32[] memory hs = new bytes32[](1);
    vm.prank(auditorA);
    vm.expectRevert(bytes("SafeGuard: ZeroHash"));
    guard.addMessageHash(address(safe), ns, hs);
  }

  function test_addMessageHashBatch() public {
    STx memory t = _transfer(recipient, 1);
    uint256 n = safe.nonce();
    uint256[] memory ns = new uint256[](2);
    bytes32[] memory hs = new bytes32[](2);
    (ns[0], hs[0]) = (n, keccak256("other"));
    (ns[1], hs[1]) = (n, _hash(t));
    vm.prank(auditorA);
    guard.addMessageHash(address(safe), ns, hs);
    _exec(t);
  }

  /// same auditor re-adding a live hash is a no-op: no revert, and it still counts once
  function test_reAddingHashIsNoop() public {
    STx memory t = _transfer(stranger, 1);
    bytes32 h = _approve(auditorA, t);
    _approve(auditorA, t);
    (address a1, , address a2, ) = guard.approvals(address(safe), h);
    assertEq(a1, auditorA);
    assertEq(a2, address(0));
    _execReverts(t, "SafeGuard: Timelocked");
  }

  /// a fully expired approval is renewed (clock restarts) by adding the hash again
  function test_expiredApprovalRenews() public {
    STx memory t = _transfer(stranger, 1);
    _approve(auditorA, t);
    vm.warp(block.timestamp + 7 days);
    _execReverts(t, "SafeGuard: Expired");
    _approve(auditorA, t);
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(t);
  }


  function test_approvalExpires() public {
    STx memory t = _transfer(stranger, 1);
    _approve(auditorA, t);
    vm.warp(block.timestamp + 7 days - 1);
    _exec(t);

    STx memory u = _transfer(recipient, 1);
    _approve(auditorA, u);
    vm.warp(block.timestamp + 7 days);
    _execReverts(u, "SafeGuard: Expired");
  }

  function test_removedAuditorsApprovalStopsCounting() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    _approve2(t);
    vm.prank(address(safe));
    guard.removeAuditor(auditorA);
    vm.warp(block.timestamp + 1 days);
    _execReverts(t, "SafeGuard: NotApproved"); // Config needs 2 live approvals

    _approve(auditorC, t); // takes the dead slot; Config clock restarts at this approval
    _execReverts(t, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(t);
  }

  function test_otherAuditorRemovalKeepsApprovals() public {
    STx memory t = _transfer(recipient, 1);
    _approve(auditorA, t);
    vm.prank(address(safe));
    guard.removeAuditor(auditorC);
    _exec(t);
  }

  function test_removeAuditorKeepsMinimum() public {
    vm.startPrank(address(safe));
    guard.removeAuditor(auditorC);
    vm.expectRevert(bytes("SafeGuard: TooFewAuditors"));
    guard.removeAuditor(auditorB);
    guard.addAuditor(stranger); // replace = add, then remove
    guard.removeAuditor(auditorB);
    vm.stopPrank();
    assertTrue(_has(guard.auditors(address(safe)), stranger));
  }

  /* ============ escape hatch ============ */

  function test_escapeCallsNeedNoApproval() public {
    _exec(_onGuard(abi.encodeCall(SafeGuard.proposeAuditorReplacement, (auditorA, stranger))));
    _exec(_onGuard(abi.encodeCall(SafeGuard.proposeGuardChange, (address(0)))));
    _exec(_onGuard(abi.encodeCall(SafeGuard.cancelEscape, (bytes32(0)))));
  }

  function test_escapeNeedsNoExecutor() public {
    // every executor lost: the owners still reach the escape hatch
    _execAs(stranger, _onGuard(abi.encodeCall(SafeGuard.proposeAuditorReplacement, (auditorA, target))));
    _execAs(stranger, _onGuard(abi.encodeCall(SafeGuard.proposeGuardChange, (address(0)))));
    _execAs(stranger, _onGuard(abi.encodeCall(SafeGuard.cancelEscape, (bytes32(0)))));

    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 7 days);
    _execAs(stranger, _self(abi.encodeWithSignature("setGuard(address)", address(0))));
    assertEq(guard.escapeEta(address(safe), guard.guardEscapeId(address(0))), 0);

    // anything else still needs an executor
    vm.expectRevert(bytes("SafeGuard: NotExecutor"));
    _execAs(stranger, _self(""));
    bytes memory padded = abi.encodePacked(abi.encodeCall(SafeGuard.proposeGuardChange, (address(0))), uint8(0));
    vm.expectRevert(bytes("SafeGuard: NotExecutor"));
    _execAs(stranger, _onGuard(padded));
  }

  function test_escapeExemptionIsExact() public {
    _execReverts(_onGuard(abi.encodeCall(SafeGuard.removeAuditor, (auditorA))), "SafeGuard: NotApproved");
    bytes memory padded = abi.encodePacked(abi.encodeCall(SafeGuard.proposeGuardChange, (address(0))), uint8(0));
    _execReverts(_onGuard(padded), "SafeGuard: NotApproved");
    STx memory withValue = _onGuard(abi.encodeCall(SafeGuard.proposeGuardChange, (address(0))));
    withValue.value = 1;
    _execReverts(withValue, "SafeGuard: NotApproved");
    // inside a batch the escape call is plain Config
    _assertTier(
      _batch(_packed(address(guard), 0, abi.encodeCall(SafeGuard.proposeGuardChange, (address(0))))),
      guard.CONFIG(),
      false
    );
  }

  function test_auditorEscapeReplaces() public {
    STx memory pending = _transfer(stranger, 1);
    _approve(auditorA, pending);

    vm.prank(address(safe));
    guard.proposeAuditorReplacement(auditorA, stranger);
    vm.expectRevert(bytes("SafeGuard: EscapeNotReady"));
    guard.executeAuditorReplacement(address(safe), auditorA, stranger);

    vm.warp(block.timestamp + 7 days);
    vm.prank(target); // anyone
    guard.executeAuditorReplacement(address(safe), auditorA, stranger);

    address[] memory now_ = guard.auditors(address(safe));
    assertEq(now_.length, 3);
    assertTrue(_has(now_, stranger));
    assertFalse(_has(now_, auditorA));
    _execReverts(pending, "SafeGuard: NotApproved"); // the replaced auditor's approval no longer counts

    vm.expectRevert(bytes("SafeGuard: EscapeNotReady"));
    guard.executeAuditorReplacement(address(safe), auditorA, stranger); // one-shot
  }

  function test_escapeProposalValidation() public {
    vm.startPrank(address(safe));
    vm.expectRevert(bytes("SafeGuard: InvalidAuditor"));
    guard.proposeAuditorReplacement(stranger, target);
    vm.expectRevert(bytes("SafeGuard: AuditorExists"));
    guard.proposeAuditorReplacement(auditorA, auditorB);
    vm.expectRevert(bytes("SafeGuard: AuditorExists"));
    guard.proposeAuditorReplacement(auditorA, auditorA);
    vm.stopPrank();
  }

  function test_escapeRemovalKeepsMinimum() public {
    vm.startPrank(address(safe));
    guard.proposeAuditorReplacement(auditorA, address(0));
    guard.proposeAuditorReplacement(auditorB, address(0));
    vm.stopPrank();
    vm.warp(block.timestamp + 7 days);
    guard.executeAuditorReplacement(address(safe), auditorA, address(0));
    vm.expectRevert(bytes("SafeGuard: TooFewAuditors"));
    guard.executeAuditorReplacement(address(safe), auditorB, address(0));
  }



  function test_safeCancelsEscape() public {
    bytes32 id = guard.guardEscapeId(address(0));
    vm.startPrank(address(safe));
    guard.proposeGuardChange(address(0));
    guard.cancelEscape(id);
    vm.expectRevert(bytes("SafeGuard: NoEscape"));
    guard.cancelEscape(id);
    vm.stopPrank();
  }

  function test_guardEscapeAllowsSetGuardWithoutAuditors() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    _execReverts(t, "SafeGuard: NotApproved");

    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 7 days - 1);
    _execReverts(t, "SafeGuard: NotApproved");
    vm.warp(block.timestamp + 1);
    _exec(t);
    assertEq(guard.escapeEta(address(safe), guard.guardEscapeId(address(0))), 0);

    // only the proposed guard
    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 7 days);
    _execReverts(_self(abi.encodeWithSignature("setGuard(address)", stranger)), "SafeGuard: NotApproved");
  }

  function test_guardEscapeExpires() public {
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 14 days); // ESCAPE_DELAY + ESCAPE_WINDOW
    _execReverts(t, "SafeGuard: NotApproved"); // plain Config again
    vm.prank(address(safe));
    guard.proposeGuardChange(address(0)); // the owners propose again
    vm.warp(block.timestamp + 14 days - 1);
    _exec(t);
  }

  function test_auditorEscapeExpires() public {
    vm.startPrank(address(safe));
    guard.proposeAuditorReplacement(auditorA, stranger);
    guard.proposeAuditorReplacement(auditorB, target);
    vm.stopPrank();
    vm.warp(block.timestamp + 14 days - 1);
    guard.executeAuditorReplacement(address(safe), auditorA, stranger);
    vm.warp(block.timestamp + 1);
    vm.expectRevert(bytes("SafeGuard: EscapeExpired"));
    guard.executeAuditorReplacement(address(safe), auditorB, target);
  }

  /* ============ spender allowance caps ============ */

  address spender = makeAddr("spender");

  function _spenderToken() internal returns (AllowanceToken t) {
    t = new AllowanceToken();
    vm.startPrank(address(safe));
    guard.setAllowanceCap(address(t), spender, 100);
    guard.setCap(address(t), 150);
    vm.stopPrank();
  }

  function _approveTx(AllowanceToken t, address sp, uint256 amt) internal pure returns (STx memory) {
    return _tx(address(t), abi.encodeWithSignature("approve(address,uint256)", sp, amt));
  }

  function _increaseTx(AllowanceToken t, address sp, uint256 amt) internal pure returns (STx memory) {
    return _tx(address(t), abi.encodeWithSignature("increaseAllowance(address,uint256)", sp, amt));
  }

  /// the allowance the next tx leaves behind
  function _leaveAllowance(AllowanceToken t, uint256 amt) internal {
    bytes memory set = abi.encodeCall(AllowanceToken.setAllowance, (address(safe), spender, amt));
    safe.setEffect(abi.encodeCall(GnosisSafeMock.poke, (address(t), set)));
  }

  function test_approveWithinAllowanceCapIsRoutine() public {
    AllowanceToken t = _spenderToken();
    STx memory a = _approveTx(t, spender, 100);
    bytes32 h = _approve(auditorA, a);
    uint8 routine = guard.ROUTINE();
    _leaveAllowance(t, 100);
    vm.expectEmit(true, true, false, true, address(guard));
    emit TxAuthorized(address(safe), h, routine, false);
    _exec(a);
    assertEq(guard.used(address(safe), address(t)), 100); // the allowance granted counts against the daily cap
  }

  /// what a spender can pull is granted from the token's daily cap, so re-approving after each pull is bounded
  function test_reApprovingIsBoundedByTheDailyCap() public {
    AllowanceToken t = _spenderToken(); // allowance cap 100, daily cap 150
    STx memory a = _approveTx(t, spender, 100);
    _approve(auditorA, a);
    _exec(a); // the spender then pulls everything: allowance back to 0
    STx memory b = _approveTx(t, spender, 100);
    _approve(auditorA, b);
    _execReverts(b, "SafeGuard: Timelocked"); // 100 + 100 > 150

    // re-approving an allowance still in place counts again: an earlier call in the same tx may have spent it
    t.setAllowance(address(safe), spender, 100);
    _execReverts(b, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(b);
    assertEq(guard.used(address(safe), address(t)), 100);
  }

  /// independent review F1: no Safe tx may start while another one of the same Safe is classified, not even an
  /// escape call or a rejection, whose checkAfterExecution would otherwise settle the running tx early
  function test_nestedEscapeOrRejectionRefused() public {
    bytes[] memory nested = new bytes[](2);
    nested[0] = abi.encodeWithSelector(
      GnosisSafeMock.execTransaction.selector,
      address(guard),
      0,
      abi.encodeCall(SafeGuard.cancelEscape, (bytes32(uint256(1)))),
      Enum.Operation.Call,
      1,
      0,
      0,
      address(0),
      address(0),
      ""
    );
    nested[1] = abi.encodeWithSelector(
      GnosisSafeMock.execTransaction.selector,
      address(safe),
      0,
      "",
      Enum.Operation.Call,
      0,
      0,
      0,
      address(0),
      address(0),
      ""
    );
    STx memory t = _transfer(recipient, 100);
    _approve(auditorA, t);
    for (uint256 i; i < nested.length; i++) {
      safe.setEffect(nested[i]);
      _execReverts(t, "SafeGuard: Reentrant");
    }
    safe.setEffect("");
    _exec(t);
    assertEq(guard.used(address(safe), token), 100);
  }

  function test_approveWithoutErc20AllowanceIsNotRoutine() public {
    // e.g. ERC721 approve(to, tokenId) shares the selector but has no allowance(owner, spender)
    vm.prank(address(safe));
    guard.setAllowanceCap(token, spender, 100);
    _assertTier(_tx(token, abi.encodeWithSignature("approve(address,uint256)", spender, 1)), guard.CRITICAL(), true);
  }

  function test_approveOverAllowanceCapIsEmergencyEligible() public {
    AllowanceToken t = _spenderToken();
    STx memory a = _approveTx(t, spender, 101);
    _approve(auditorA, a);
    _execReverts(a, "SafeGuard: Timelocked");
    _approve(auditorB, a);
    _leaveAllowance(t, 101); // an approved Critical tx may leave more than the cap
    _exec(a);
  }

  function test_approveUnlistedSpenderNeverEmergency() public {
    AllowanceToken t = _spenderToken();
    STx memory a = _approveTx(t, recipient, 1); // an allowlisted recipient is not a listed spender
    _approve2(a);
    _execReverts(a, "SafeGuard: Timelocked");
    vm.warp(block.timestamp + 1 days);
    _exec(a);
  }

  function test_increaseAllowanceCountsCurrentAllowance() public {
    AllowanceToken t = _spenderToken();
    t.setAllowance(address(safe), spender, 60);
    _assertTier(_increaseTx(t, spender, 50), guard.CRITICAL(), true);
    STx memory ok = _increaseTx(t, spender, 40);
    _approve(auditorA, ok);
    _exec(ok);
  }

  function test_allowanceLeftOverCapRevertsAfterExecution() public {
    // approve(60) and increaseAllowance(60) each fit the allowance cap of 100; together they leave 120
    AllowanceToken t = _spenderToken();
    bytes memory txs = abi.encodePacked(
      _packed(address(t), 0, _approveTx(t, spender, 60).data),
      _packed(address(t), 0, _increaseTx(t, spender, 60).data)
    );
    STx memory b = _batch(txs);
    _approve(auditorA, b);
    _leaveAllowance(t, 120);
    _execReverts(b, "SafeGuard: AllowanceCap");
  }

  /* ============ amount caps on allowlisted calls ============ */

  bytes4 constant DEPOSIT = bytes4(keccak256("deposit(uint256,address)"));
  bytes4 constant REDEEM = bytes4(keccak256("redeem(uint256,address,address)"));
  bytes4 constant MOOLAH_WITHDRAW =
    bytes4(keccak256("withdraw((address,address,address,address,uint256),uint256,uint256,address,address)"));
  bytes4 constant OFT_SEND =
    bytes4(keccak256("send((uint32,bytes32,uint256,uint256,bytes,bytes,bytes),(uint256,uint256),address)"));
  bytes4 constant PERMIT2_APPROVE = bytes4(keccak256("approve(address,address,uint160,uint48)"));

  struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
  }

  struct SendParam {
    uint32 dstEid;
    bytes32 to;
    uint256 amountLD;
    uint256 minAmountLD;
    bytes extraOptions;
    bytes composeMsg;
    bytes oftCmd;
  }

  struct MessagingFee {
    uint256 nativeFee;
    uint256 lzTokenFee;
  }

  /// ERC4626 deposit(assets, receiver): assets capped in the vault's asset, receiver allowlisted
  function _depositRule() internal {
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), 1 << 1);
    r.amount0 = _amt(guard.AMT_FIXED(), 0, 0);
    r.amount0.token = token;
    _setRule(target, DEPOSIT, r);
  }

  function _deposit(uint256 assets) internal view returns (STx memory) {
    return _tx(target, abi.encodeWithSelector(DEPOSIT, assets, address(safe)));
  }

  function test_ruleAmountWithinCapIsRoutine() public {
    _depositRule();
    STx memory t = _deposit(60);
    _approve(auditorA, t);
    _exec(t);
    assertEq(guard.used(address(safe), token), 60);
  }

  function test_ruleAmountOverCapNeedsDelayOrTwoAuditors() public {
    _depositRule();
    STx memory t = _deposit(101);
    _approve(auditorA, t);
    _execReverts(t, "SafeGuard: Timelocked");
    _approve(auditorB, t);
    _exec(t); // emergency
    assertEq(guard.used(address(safe), token), 0); // an over-cap amount is not counted
    _assertTier(_deposit(type(uint256).max), guard.CRITICAL(), true);
  }

  function test_ruleAmountsShareTheDailyCapWithTransfers() public {
    _depositRule();
    STx memory a = _transfer(recipient, 60);
    _approve(auditorA, a);
    _exec(a);
    STx memory b = _deposit(50);
    _approve(auditorA, b);
    _execReverts(b, "SafeGuard: Timelocked");

    bytes memory one = _packed(target, 0, _deposit(60).data);
    _assertTier(_batch(abi.encodePacked(one, one)), guard.CRITICAL(), true);
  }

  function test_ruleParamNotInCalldataNeverEmergency() public {
    _depositRule();
    _assertTier(_tx(target, abi.encodeWithSelector(DEPOSIT, uint256(1))), guard.CRITICAL(), false); // no receiver
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), 0);
    r.amount0 = _amt(guard.AMT_FIXED(), 0, 0);
    _setRule(target, DEPOSIT, r);
    _assertTier(_tx(target, abi.encodePacked(DEPOSIT)), guard.CRITICAL(), false); // no amount
  }

  function test_ruleSharesCappedInTheShareToken() public {
    // ERC4626 redeem(shares, receiver, owner): shares are the vault's own token
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), (1 << 1) | (1 << 2));
    r.amount0 = _amt(guard.AMT_TARGET(), 0, 0);
    _setRule(target, REDEEM, r);
    vm.prank(address(safe));
    guard.setCap(target, 10);
    STx memory ok = _tx(target, abi.encodeWithSelector(REDEEM, 10, address(safe), address(safe)));
    _approve(auditorA, ok);
    _exec(ok);
    assertEq(guard.used(address(safe), target), 10);
    _assertTier(_tx(target, abi.encodeWithSelector(REDEEM, 11, address(safe), address(safe))), guard.CRITICAL(), true);
  }

  function _moolahWithdraw(uint256 assets, uint256 shares, address receiver) internal view returns (STx memory) {
    MarketParams memory mp = MarketParams(token, stranger, stranger, stranger, 0.8e18);
    return _tx(target, abi.encodeWithSelector(MOOLAH_WITHDRAW, mp, assets, shares, address(safe), receiver));
  }

  function test_ruleTokenFromCalldataAndZeroShares() public {
    // Moolah withdraw(marketParams, assets, shares, onBehalf, receiver): assets are capped in marketParams.loanToken;
    // shares are no token, so withdrawing by shares is over cap
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), (1 << 7) | (1 << 8));
    r.amount0 = _amt(guard.AMT_WORD(), 5, 0); // tokenWord 0: loanToken
    r.amount1 = _amt(guard.AMT_ZERO(), 6, 0);
    _setRule(target, MOOLAH_WITHDRAW, r);
    STx memory ok = _moolahWithdraw(60, 0, recipient);
    _approve(auditorA, ok);
    _exec(ok);
    assertEq(guard.used(address(safe), token), 60);
    _assertTier(_moolahWithdraw(0, 1, recipient), guard.CRITICAL(), true);
    _assertTier(_moolahWithdraw(1, 0, stranger), guard.CRITICAL(), false);
  }

  function _send(bytes32 to, uint256 amount, address refund) internal view returns (STx memory) {
    SendParam memory p = SendParam(30102, to, amount, amount, "", "", "");
    return _tx(target, abi.encodeWithSelector(OFT_SEND, p, MessagingFee(0, 0), refund));
  }

  function test_ruleParamsInsideDynamicStruct() public {
    // LayerZero OFT send(SendParam, MessagingFee, refundAddress): `to` and amountLD sit inside the dynamic SendParam
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), 1 << 3); // refundAddress
    (r.recipientWord, r.recipientInner) = (0, 2); // SendParam.to
    r.amount0 = _amt(guard.AMT_FIXED(), 0, 3); // SendParam.amountLD
    r.amount0.token = token;
    _setRule(target, OFT_SEND, r);
    bytes32 to = bytes32(uint256(uint160(recipient)));
    STx memory ok = _send(to, 60, address(safe));
    _approve(auditorA, ok);
    _exec(ok);
    assertEq(guard.used(address(safe), token), 60);
    _assertTier(_send(to, 101, address(safe)), guard.CRITICAL(), true);
    _assertTier(_send(bytes32(uint256(uint160(stranger))), 1, address(safe)), guard.CRITICAL(), false);
    _assertTier(_send(keccak256("non-EVM account"), 1, address(safe)), guard.CRITICAL(), false);
    _assertTier(_send(to, 1, stranger), guard.CRITICAL(), false);
  }

  function test_permit2ApproveCappedInItsToken() public {
    // Permit2 approve(token, spender, amount, expiration): token and amount from calldata, spender allowlisted
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), 1 << 1);
    r.amount0 = _amt(guard.AMT_WORD(), 2, 0); // tokenWord 0
    _setRule(target, PERMIT2_APPROVE, r);
    STx memory ok = _tx(target, abi.encodeWithSelector(PERMIT2_APPROVE, token, recipient, uint160(60), uint48(1)));
    _approve(auditorA, ok);
    _exec(ok);
    assertEq(guard.used(address(safe), token), 60);
    _assertTier(
      _tx(target, abi.encodeWithSelector(PERMIT2_APPROVE, token, stranger, uint160(1), uint48(1))),
      guard.CRITICAL(),
      false
    );
  }

  function test_setRuleAmountValidation() public {
    uint8 pause = guard.PAUSE();
    uint8 routine = guard.ROUTINE();
    SafeGuard.Rule memory r = _rule(pause, 0);
    r.amount0 = _amt(guard.AMT_FIXED(), 0, 0);
    vm.startPrank(address(safe));
    vm.expectRevert(bytes("SafeGuard: InvalidAmount"));
    guard.setRule(target, DEPOSIT, r); // a Pause rule carries no amount
    r.tier = routine;
    r.amount1.mode = 5;
    vm.expectRevert(bytes("SafeGuard: InvalidAmount"));
    guard.setRule(target, DEPOSIT, r);
    vm.stopPrank();
  }

  /* ============ after execution ============ */

  function test_settingsChangeOutsideSelfCallReverts() public {
    bytes[] memory effects = new bytes[](6);
    effects[0] = abi.encodeCall(GnosisSafeMock.changeThreshold, (1));
    effects[1] = abi.encodeCall(GnosisSafeMock.addOwnerWithThreshold, (stranger, 2));
    effects[2] = abi.encodeCall(GnosisSafeMock.enableModule, (stranger));
    effects[3] = abi.encodeCall(GnosisSafeMock.setFallbackHandler, (stranger));
    effects[4] = abi.encodeCall(GnosisSafeMock.setGuard, (address(0)));
    effects[5] = abi.encodeCall(GnosisSafeMock.setSingleton, (stranger));
    STx memory t = _transfer(recipient, 1);
    _approve(auditorA, t);
    for (uint256 i; i < effects.length; i++) {
      safe.setEffect(effects[i]);
      _execReverts(t, "SafeGuard: SafeChanged");
    }
    safe.setEffect("");
    _exec(t);
  }

  function test_selfCallMayChangeSettings() public {
    STx memory t = _self(abi.encodeWithSignature("changeThreshold(uint256)", 3));
    _approve2(t);
    safe.setEffect(abi.encodeCall(GnosisSafeMock.changeThreshold, (3)));
    _exec(t); // Critical, emergency
    assertEq(safe.getThreshold(), 3);

    bytes memory txs = abi.encodePacked(
      _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 1)),
      _packed(address(safe), 0, abi.encodeWithSignature("enableModule(address)", stranger))
    );
    STx memory b = _batch(txs);
    _approve2(b);
    vm.warp(block.timestamp + 1 days);
    safe.setEffect(abi.encodeCall(GnosisSafeMock.enableModule, (stranger)));
    _exec(b);
  }

  function test_escapeSetGuardPassesAfterExecution() public {
    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 7 days);
    safe.setEffect(abi.encodeCall(GnosisSafeMock.setGuard, (address(0))));
    _exec(_self(abi.encodeWithSignature("setGuard(address)", address(0))));
    assertEq(safe.getGuard(), address(0));
  }

  function test_capCountsOnlySucceededTx() public {
    STx memory t = _transfer(recipient, 60);
    _approve(auditorA, t);
    safe.setFailNext();
    _exec(t);
    assertEq(guard.used(address(safe), token), 0);
    STx memory u = _transfer(recipient, 100); // the whole cap is still there
    _approve(auditorA, u);
    _exec(u);
    assertEq(guard.used(address(safe), token), 100);
  }

  function test_nestedExecReverts() public {
    vm.prank(address(safe));
    guard.addExecutor(address(safe));
    STx memory outer = _transfer(recipient, 1);
    _approve(auditorA, outer);
    bytes memory inner = abi.encodeWithSignature("transfer(address,uint256)", recipient, 2);
    safe.setEffect(
      abi.encodeWithSelector(
        GnosisSafeMock.execTransaction.selector,
        token,
        0,
        inner,
        Enum.Operation.Call,
        0,
        0,
        0,
        address(0),
        address(0),
        ""
      )
    );
    _execReverts(outer, "SafeGuard: Reentrant");
  }

  /* ============ review fixes ============ */

  /// audit REE-002: an auditor can withdraw their own approval
  function test_auditorRevokesOwnApproval() public {
    STx memory t = _transfer(recipient, 1);
    bytes32 h = _approve(auditorA, t);
    bytes32[] memory hs = new bytes32[](1);
    hs[0] = h;
    vm.prank(auditorB); // not theirs: no effect
    guard.revokeMessageHash(address(safe), hs);
    vm.prank(auditorA);
    guard.revokeMessageHash(address(safe), hs);
    _execReverts(t, "SafeGuard: NotApproved");
    vm.expectRevert(bytes("SafeGuard: NotAuditor"));
    vm.prank(stranger);
    guard.revokeMessageHash(address(safe), hs);
  }

  /// audit PATH-S03-001: the guard can never become the Safe's fallback handler
  function test_guardAsFallbackHandlerRejected() public {
    STx memory t = _self(abi.encodeWithSignature("setFallbackHandler(address)", address(guard)));
    _approve2(t);
    vm.warp(block.timestamp + 1 days);
    _execReverts(t, "SafeGuard: GuardAsFallbackHandler");
    bytes memory inBatch = _packed(address(safe), 0, t.data);
    _execReverts(_batch(inBatch), "SafeGuard: GuardAsFallbackHandler");
  }

  /// a checkAfterExecution forwarded by a fallback handler (sender appended) does not settle the running tx
  function test_forwardedCheckAfterExecutionIgnored() public {
    address[] memory targets = new address[](2);
    bytes[] memory datas = new bytes[](2);
    targets[0] = address(guard);
    datas[0] = abi.encodePacked(abi.encodeCall(SafeGuard.checkAfterExecution, (bytes32(0), true)), address(this));
    targets[1] = address(safe);
    datas[1] = abi.encodeCall(GnosisSafeMock.enableModule, (stranger));
    STx memory t = _transfer(recipient, 1);
    _approve(auditorA, t);
    safe.setEffect(abi.encodeCall(GnosisSafeMock.pokeAll, (targets, datas)));
    _execReverts(t, "SafeGuard: SafeChanged");
  }

  /// a self-call only clears the settings it targets for the after-execution check
  function test_selfCallClearsOnlyItsOwnSettings() public {
    bytes memory txs = abi.encodePacked(
      _packed(address(safe), 0, abi.encodeWithSignature("changeThreshold(uint256)", 2)),
      _packed(token, 0, abi.encodeWithSignature("transfer(address,uint256)", recipient, 1))
    );
    STx memory b = _batch(txs);
    _approve2(b); // Critical, emergency
    safe.setEffect(abi.encodeCall(GnosisSafeMock.enableModule, (stranger)));
    _execReverts(b, "SafeGuard: SafeChanged");
    safe.setEffect(abi.encodeCall(GnosisSafeMock.changeThreshold, (2)));
    _exec(b);
  }

  /// the escape setGuard needs safeTxGas = 0, so a failing setGuard cannot use the escape up
  function test_guardEscapeNeedsZeroSafeTxGas() public {
    vm.prank(address(safe));
    guard.proposeGuardChange(address(0));
    vm.warp(block.timestamp + 7 days);
    STx memory t = _self(abi.encodeWithSignature("setGuard(address)", address(0)));
    t.safeTxGas = 1;
    _execReverts(t, "SafeGuard: NotApproved");
    assertTrue(guard.escapeEta(address(safe), guard.guardEscapeId(address(0))) != 0);
    t.safeTxGas = 0;
    _exec(t);
  }

  /// RULE_VALUE: a bridge fee paid to the target within the native cap, the target need not be a recipient
  function test_ruleValuePaysTheTargetWithinTheNativeCap() public {
    vm.prank(address(safe));
    guard.setCap(address(0), 100);
    SafeGuard.Rule memory r = _rule(guard.ROUTINE(), 0);
    _setRule(target, DEPOSIT, r);
    STx memory t = _deposit(1);
    t.value = 10;
    _assertTier(t, guard.CRITICAL(), false); // without the flag: native to a non-recipient

    r.flags = guard.RULE_VALUE();
    _setRule(target, DEPOSIT, r);
    STx memory u = _deposit(1);
    u.value = 10;
    _approve(auditorA, u);
    _exec(u);
    assertEq(guard.used(address(safe), address(0)), 10);
    u = _deposit(2);
    u.value = 91;
    _approve(auditorA, u);
    _execReverts(u, "SafeGuard: Timelocked"); // over the native cap
    _approve(auditorB, u);
    _execReverts(u, "SafeGuard: Timelocked"); // the target is no recipient: no emergency path (independent review F3)

    uint8 pause = guard.PAUSE();
    r.tier = pause;
    vm.startPrank(address(safe));
    vm.expectRevert(bytes("SafeGuard: InvalidAmount"));
    guard.setRule(target, DEPOSIT, r);
    r.tier = 2;
    r.flags = 2;
    vm.expectRevert(bytes("SafeGuard: InvalidFlags"));
    guard.setRule(target, DEPOSIT, r);
    vm.stopPrank();
  }
}
