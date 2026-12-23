// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";

import { MockERC20 } from "../src/mock/MockERC20.sol";
import { VeListaInterestRebater } from "../src/VeListaInterestRebater.sol";

contract VeListaInterestRebaterTest is Test {
  MockERC20 lisUSD;
  VeListaInterestRebater rebater;

  address admin = makeAddr("admin");
  address bot = makeAddr("bot");
  address manager = makeAddr("manager");
  address pauser = makeAddr("pauser");

  function setUp() public {
    lisUSD = new MockERC20("lisUSD", "lisUSD");

    VeListaInterestRebater rebaterImpl = new VeListaInterestRebater();

    ERC1967Proxy proxy_ = new ERC1967Proxy(
      address(rebaterImpl),
      abi.encodeWithSelector(VeListaInterestRebater.initialize.selector, admin, manager, bot, pauser, address(lisUSD))
    );

    rebater = VeListaInterestRebater(address(proxy_));

    assertEq(address(lisUSD), rebater.lisUSD());
    assertEq(type(uint256).max, rebater.lastSetTime());
    assertEq(1 days, rebater.waitingPeriod());

    assertEq(bytes32(0), rebater.merkleRoot());
    assertEq(bytes32(0), rebater.pendingMerkleRoot());
  }

  function test_pendingMerkleRoot() public {
    bytes32 _merkleRoot = bytes32(0x0000000000000000000000000000000000000000000000000000000000000001);

    vm.startPrank(bot);
    vm.expectRevert("Invalid pending merkle root");
    rebater.acceptMerkleRoot();

    rebater.setPendingMerkleRoot(_merkleRoot); // success

    vm.expectRevert("Invalid new merkle root");
    rebater.setPendingMerkleRoot(_merkleRoot);

    assertEq(_merkleRoot, rebater.pendingMerkleRoot());
    assertEq(block.timestamp, rebater.lastSetTime());
    assertEq(bytes32(0), rebater.merkleRoot());

    vm.expectRevert("Not ready to accept");
    rebater.acceptMerkleRoot();

    skip(1 days);
    rebater.acceptMerkleRoot(); // success

    assertEq(bytes32(0), rebater.pendingMerkleRoot());
    assertEq(type(uint).max, rebater.lastSetTime());
    assertEq(_merkleRoot, rebater.merkleRoot());

    vm.expectRevert("Invalid pending merkle root");
    rebater.acceptMerkleRoot();
  }

  function test_emergencyWithdraw() public {
    deal(address(lisUSD), address(rebater), 99 ether);

    vm.expectRevert();
    rebater.emergencyWithdraw();

    vm.prank(manager);
    rebater.emergencyWithdraw(); // success

    assertEq(99 ether, lisUSD.balanceOf(address(manager)));
    assertEq(0, lisUSD.balanceOf(address(rebater)));
  }

  function test_revokePendingMerkleRoot() public {
    bytes32 _merkleRoot = bytes32(0x0000000000000000000000000000000000000000000000000000000000000002);

    vm.expectRevert("Pending merkle root is zero");
    vm.prank(manager);
    rebater.revokePendingMerkleRoot();

    vm.prank(bot);
    rebater.setPendingMerkleRoot(_merkleRoot);
    assertEq(_merkleRoot, rebater.pendingMerkleRoot());
    assertEq(block.timestamp, rebater.lastSetTime());

    vm.prank(manager);
    rebater.revokePendingMerkleRoot();
    assertEq(bytes32(0), rebater.pendingMerkleRoot());
    assertEq(type(uint).max, rebater.lastSetTime());

    vm.prank(bot);
    rebater.setPendingMerkleRoot(_merkleRoot);
    assertEq(_merkleRoot, rebater.pendingMerkleRoot());
    assertEq(block.timestamp, rebater.lastSetTime());

    vm.prank(pauser);
    rebater.pause();
    assertTrue(rebater.paused());

    vm.prank(manager);
    rebater.revokePendingMerkleRoot();
    assertEq(bytes32(0), rebater.pendingMerkleRoot());
    assertEq(type(uint).max, rebater.lastSetTime());
  }

  function test_changeWaitingPeriod() public {
    vm.expectRevert("Invalid waiting period");
    vm.startPrank(manager);
    rebater.changeWaitingPeriod(5 hours);

    rebater.changeWaitingPeriod(7 hours); // success
    assertEq(7 hours, rebater.waitingPeriod());

    vm.expectRevert("Invalid waiting period");
    rebater.changeWaitingPeriod(7 hours);
  }

  function test_setBotRoleAdmin_byAdmin() public {
    bytes32 botRole = rebater.BOT();
    // initialize() already sets MANAGER as the BOT admin
    assertEq(rebater.getRoleAdmin(botRole), rebater.MANAGER());

    // put the proxy back into the state of one initialized before that change:
    // clear RoleData.adminRole of BOT in the AccessControl namespaced storage
    bytes32 accessControlSlot = 0x02dd7bc7dec4dceedda775e58dd541e08a116c6c53815c0bd028192f7b626800;
    vm.store(address(rebater), bytes32(uint256(keccak256(abi.encode(botRole, accessControlSlot))) + 1), bytes32(0));
    assertEq(rebater.getRoleAdmin(botRole), rebater.DEFAULT_ADMIN_ROLE());

    vm.prank(admin);
    rebater.setBotRoleAdmin();
    assertEq(rebater.getRoleAdmin(botRole), rebater.MANAGER());

    // MANAGER can now revoke and grant BOT.
    address newBot = makeAddr("newBot");
    vm.startPrank(manager);
    rebater.revokeRole(botRole, bot);
    assertFalse(rebater.hasRole(botRole, bot));
    rebater.grantRole(botRole, newBot);
    assertTrue(rebater.hasRole(botRole, newBot));
    vm.stopPrank();

    // DEFAULT_ADMIN_ROLE no longer administers BOT.
    bytes32 managerRole = rebater.MANAGER();
    vm.expectRevert(
      abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, admin, managerRole)
    );
    vm.prank(admin);
    rebater.grantRole(botRole, bot);
  }

  function test_setBotRoleAdmin_onlyAdmin() public {
    bytes32 adminRole = rebater.DEFAULT_ADMIN_ROLE();
    vm.expectRevert(
      abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, manager, adminRole)
    );
    vm.prank(manager);
    rebater.setBotRoleAdmin();
  }
}
