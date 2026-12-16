// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import "../../src/emergencySwitchHub/EmergencySwitchHub.sol";
import { PausableMock } from "../../src/emergencySwitchHub/PausableMock.sol";

/// @dev Upgrades the live BSC hub on a fork, then exercises it against the live Moolah and timelocks
contract EmergencySwitchHubTest is Test {
  address constant ADMIN_TIMELOCK = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;
  address constant LENDING_TIMELOCK = 0x2e2807F88C381Cb0CC55c808a751fC1E3fcCbb85;
  address constant TIMELOCK_NEW = 0x5E3358352153c864E2b1F03c620f80d66Bd30752;
  address constant MANAGER_SAFE = 0x8d388136d578dCD791D081c6042284CED6d9B0c6;
  address constant TIMELOCK_ADMIN_SAFE = 0x08aE09467ff962aF105c23775B9Bc8EAa175D27F;
  address constant PAUSER_SAFE = 0xEEfebb1546d88EA0909435DF6f615084DD3c5Bd8;
  address constant AUTO_PAUSER = 0x26c2Dd279dAcefdC6B26fE0D9DAEe32d817cabbF;
  address constant MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;

  bytes32 constant MANAGER = keccak256("MANAGER");
  bytes32 constant PAUSER = keccak256("PAUSER");

  EmergencySwitchHub hub = EmergencySwitchHub(0x4455E7aE8b0F5cDdFEfeF5CEfDFC62F51A8801DF);

  function setUp() public {
    vm.createSelectFork(vm.envOr("BSC_RPC", string("https://bsc-dataseed.binance.org")));

    address impl = address(new EmergencySwitchHub());
    vm.prank(ADMIN_TIMELOCK);
    hub.upgradeToAndCall(impl, "");
  }

  function test_upgrade_keepsRoles() public {
    assertTrue(hub.hasRole(hub.DEFAULT_ADMIN_ROLE(), ADMIN_TIMELOCK));
    assertTrue(hub.hasRole(MANAGER, MANAGER_SAFE));
    assertTrue(hub.hasRole(PAUSER, PAUSER_SAFE));
    assertTrue(hub.hasRole(PAUSER, AUTO_PAUSER));
    assertEq(hub.getRoleAdmin(PAUSER), MANAGER);
  }

  function test_pauseAndUnpause() public {
    // never registered on the old hub: granting the role is enough
    PausableMock mock = new PausableMock("Mock", address(hub));
    address[] memory targets = new address[](2);
    targets[0] = MOOLAH;
    targets[1] = address(mock);

    vm.startPrank(PAUSER_SAFE);
    hub.pauseContracts(targets);
    hub.pauseContracts(targets); // already paused: skipped
    vm.stopPrank();
    assertTrue(IPausable(MOOLAH).paused());
    assertTrue(mock.paused());

    _expectMissingRole(PAUSER_SAFE, MANAGER);
    vm.prank(PAUSER_SAFE);
    hub.unpauseContracts(targets);

    vm.startPrank(MANAGER_SAFE);
    hub.unpauseContracts(targets);
    hub.unpauseContracts(targets); // not paused: skipped
    vm.stopPrank();
    assertFalse(IPausable(MOOLAH).paused());
    assertFalse(mock.paused());
  }

  function test_pauseContracts_revertsWithoutRoleOnHub() public {
    address[] memory targets = new address[](1);
    targets[0] = MOOLAH;
    _expectMissingRole(address(this), PAUSER);
    hub.pauseContracts(targets);
  }

  function test_pauseContracts_revertsWithoutRoleOnTarget() public {
    address[] memory targets = new address[](2);
    targets[0] = MOOLAH;
    targets[1] = address(new PausableMock("Mock", address(this)));
    vm.prank(PAUSER_SAFE);
    vm.expectRevert("PausableMock/not-EmergencySwitchHub");
    hub.pauseContracts(targets);
    assertFalse(IPausable(MOOLAH).paused());
  }

  function test_cancel_allTimelocks() public {
    _cancel(ADMIN_TIMELOCK, TIMELOCK_ADMIN_SAFE);
    _cancel(LENDING_TIMELOCK, MANAGER_SAFE);
    _cancel(TIMELOCK_NEW, MANAGER_SAFE);
  }

  function test_cancel_onlyPauser() public {
    bytes32 id = _schedule(LENDING_TIMELOCK, MANAGER_SAFE);

    _expectMissingRole(MANAGER_SAFE, PAUSER);
    vm.prank(MANAGER_SAFE);
    hub.cancel(LENDING_TIMELOCK, id);

    // a pauser removed by MANAGER can no longer cancel
    vm.prank(MANAGER_SAFE);
    hub.revokeRole(PAUSER, PAUSER_SAFE);
    _expectMissingRole(PAUSER_SAFE, PAUSER);
    vm.prank(PAUSER_SAFE);
    hub.cancel(LENDING_TIMELOCK, id);
    assertTrue(TimelockController(payable(LENDING_TIMELOCK)).isOperationPending(id));
  }

  function _cancel(address timelock, address proposer) internal {
    bytes32 id = _schedule(timelock, proposer);
    vm.prank(PAUSER_SAFE);
    hub.cancel(timelock, id);
    assertFalse(TimelockController(payable(timelock)).isOperation(id));
  }

  function _schedule(address timelock, address proposer) internal returns (bytes32 id) {
    TimelockController tl = TimelockController(payable(timelock));
    bytes32 role = tl.CANCELLER_ROLE();
    vm.prank(timelock);
    tl.grantRole(role, address(hub));

    uint256 delay = tl.getMinDelay();
    vm.prank(proposer);
    tl.schedule(address(this), 0, "", 0, "hub-cancel-test", delay);
    id = tl.hashOperation(address(this), 0, "", 0, "hub-cancel-test");
    assertTrue(tl.isOperationPending(id));
  }

  function _expectMissingRole(address account, bytes32 role) internal {
    vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
  }
}
