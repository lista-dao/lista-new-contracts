// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";

import { MockERC20 } from "../src/mock/MockERC20.sol";
import { LendingRewardsDistributorV2 } from "../src/LendingRewardsDistributorV2.sol";

contract LendingRewardsDistributorV2Test is Test {
  MockERC20 lista;
  MockERC20 lisUSD;
  LendingRewardsDistributorV2 distributor;

  address admin = makeAddr("admin");
  address bot = makeAddr("bot");
  address manager = makeAddr("manager");
  address pauser = makeAddr("pauser");

  function setUp() public {
    lista = new MockERC20("lista", "lista");
    lisUSD = new MockERC20("lisUSD", "lisUSD");

    LendingRewardsDistributorV2 distributorImpl = new LendingRewardsDistributorV2();

    address[] memory tokens = new address[](2);
    tokens[0] = address(lista);
    tokens[1] = address(lisUSD);

    ERC1967Proxy proxy_ = new ERC1967Proxy(
      address(distributorImpl),
      abi.encodeWithSelector(LendingRewardsDistributorV2.initialize.selector, admin, manager, bot, pauser, tokens)
    );

    distributor = LendingRewardsDistributorV2(address(proxy_));

    assertTrue(distributor.tokens(address(lista)));
    assertTrue(distributor.tokens(address(lisUSD)));

    assertEq(type(uint256).max, distributor.lastSetTime());
    assertEq(1 days, distributor.waitingPeriod());

    assertEq(bytes32(0), distributor.merkleRoot());
    assertEq(bytes32(0), distributor.pendingMerkleRoot());
  }

  function test_pendingMerkleRoot() public {
    bytes32 _merkleRoot = bytes32(0x0000000000000000000000000000000000000000000000000000000000000001);

    vm.startPrank(bot);
    vm.expectRevert("Invalid pending merkle root");
    distributor.acceptMerkleRoot();

    distributor.setPendingMerkleRoot(_merkleRoot); // success

    vm.expectRevert("Invalid new merkle root");
    distributor.setPendingMerkleRoot(_merkleRoot); // revert on duplicate

    assertEq(_merkleRoot, distributor.pendingMerkleRoot());
    assertEq(block.timestamp, distributor.lastSetTime());
    assertEq(bytes32(0), distributor.merkleRoot());

    vm.expectRevert("Not ready to accept");
    distributor.acceptMerkleRoot();

    skip(1 days);
    distributor.acceptMerkleRoot(); // success

    assertEq(bytes32(0), distributor.pendingMerkleRoot());
    assertEq(type(uint).max, distributor.lastSetTime());
    assertEq(_merkleRoot, distributor.merkleRoot());

    vm.expectRevert("Invalid pending merkle root");
    distributor.acceptMerkleRoot();
  }

  function test_pendingMerkleRoot_wrong() public {
    bytes32 _merkleRoot1 = bytes32(0x0000000000000000000000000000000000000000000000000000000000000001);
    bytes32 _merkleRoot2 = bytes32(0x0000000000000000000000000000000000000000000000000000000000000002);

    vm.startPrank(bot);
    vm.expectRevert("Invalid pending merkle root");
    distributor.acceptMerkleRoot();

    distributor.setPendingMerkleRoot(_merkleRoot1); // success

    skip(1 hours);

    vm.expectRevert("Invalid new merkle root");
    distributor.setPendingMerkleRoot(_merkleRoot2); // revert on repeat
    vm.stopPrank();

    assertEq(_merkleRoot1, distributor.pendingMerkleRoot());

    vm.prank(manager);
    distributor.revokePendingMerkleRoot();
    assertEq(bytes32(0), distributor.pendingMerkleRoot());
    assertEq(type(uint).max, distributor.lastSetTime());

    vm.startPrank(bot);
    distributor.setPendingMerkleRoot(_merkleRoot2); // success
    assertEq(_merkleRoot2, distributor.pendingMerkleRoot());
    assertEq(block.timestamp, distributor.lastSetTime());

    skip(1 days);
    distributor.acceptMerkleRoot(); // success
    assertEq(bytes32(0), distributor.pendingMerkleRoot());
    assertEq(type(uint).max, distributor.lastSetTime());
    assertEq(_merkleRoot2, distributor.merkleRoot());

    vm.expectRevert("Invalid new merkle root");
    distributor.setPendingMerkleRoot(_merkleRoot2); // revert on existing merkle root
  }

  function test_emergencyWithdraw() public {
    deal(address(lista), address(distributor), 99 ether);

    vm.expectRevert();
    distributor.emergencyWithdraw(address(lista));

    vm.prank(manager);
    distributor.emergencyWithdraw(address(lista)); // success

    assertEq(99 ether, lista.balanceOf(address(manager)));
    assertEq(0, lista.balanceOf(address(distributor)));
  }

  function test_revokePendingMerkleRoot() public {
    bytes32 _merkleRoot = bytes32(0x0000000000000000000000000000000000000000000000000000000000000002);

    vm.expectRevert("Pending merkle root is zero");
    vm.prank(manager);
    distributor.revokePendingMerkleRoot();

    vm.prank(bot);
    distributor.setPendingMerkleRoot(_merkleRoot);
    assertEq(_merkleRoot, distributor.pendingMerkleRoot());
    assertEq(block.timestamp, distributor.lastSetTime());

    vm.prank(manager);
    distributor.revokePendingMerkleRoot();
    assertEq(bytes32(0), distributor.pendingMerkleRoot());
    assertEq(type(uint).max, distributor.lastSetTime());

    vm.prank(bot);
    distributor.setPendingMerkleRoot(_merkleRoot);
    assertEq(_merkleRoot, distributor.pendingMerkleRoot());
    assertEq(block.timestamp, distributor.lastSetTime());

    vm.prank(pauser);
    distributor.pause();
    assertTrue(distributor.paused());

    vm.prank(manager);
    distributor.revokePendingMerkleRoot();
    assertEq(bytes32(0), distributor.pendingMerkleRoot());
    assertEq(type(uint).max, distributor.lastSetTime());
  }

  function test_changeWaitingPeriod() public {
    vm.expectRevert("Invalid waiting period");
    vm.startPrank(manager);
    distributor.changeWaitingPeriod(5 hours);

    distributor.changeWaitingPeriod(7 hours); // success
    assertEq(7 hours, distributor.waitingPeriod());

    vm.expectRevert("Invalid waiting period");
    distributor.changeWaitingPeriod(7 hours);

    distributor.changeWaitingPeriod(7 days); // upper bound, success
    assertEq(7 days, distributor.waitingPeriod());

    vm.expectRevert("Invalid waiting period");
    distributor.changeWaitingPeriod(7 days + 1);
    vm.stopPrank();
  }

  function test_changeWaitingPeriod_whenPaused() public {
    vm.prank(pauser);
    distributor.pause();

    vm.prank(manager);
    distributor.changeWaitingPeriod(2 days);
    assertEq(2 days, distributor.waitingPeriod());
  }

  function test_setBotRoleAdmin_byAdmin() public {
    bytes32 botRole = distributor.BOT();
    // initialize() already sets MANAGER as the BOT admin
    assertEq(distributor.getRoleAdmin(botRole), distributor.MANAGER());

    // put the proxy back into the state of one initialized before that change:
    // clear RoleData.adminRole of BOT in the AccessControl namespaced storage
    bytes32 accessControlSlot = 0x02dd7bc7dec4dceedda775e58dd541e08a116c6c53815c0bd028192f7b626800;
    vm.store(address(distributor), bytes32(uint256(keccak256(abi.encode(botRole, accessControlSlot))) + 1), bytes32(0));
    assertEq(distributor.getRoleAdmin(botRole), distributor.DEFAULT_ADMIN_ROLE());

    vm.prank(admin);
    distributor.setBotRoleAdmin();
    assertEq(distributor.getRoleAdmin(botRole), distributor.MANAGER());

    // MANAGER can now revoke and grant BOT.
    address newBot = makeAddr("newBot");
    vm.startPrank(manager);
    distributor.revokeRole(botRole, bot);
    assertFalse(distributor.hasRole(botRole, bot));
    distributor.grantRole(botRole, newBot);
    assertTrue(distributor.hasRole(botRole, newBot));
    vm.stopPrank();

    // DEFAULT_ADMIN_ROLE no longer administers BOT.
    bytes32 managerRole = distributor.MANAGER();
    vm.expectRevert(
      abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, admin, managerRole)
    );
    vm.prank(admin);
    distributor.grantRole(botRole, bot);
  }

  function test_setBotRoleAdmin_onlyAdmin() public {
    bytes32 adminRole = distributor.DEFAULT_ADMIN_ROLE();
    vm.expectRevert(
      abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, manager, adminRole)
    );
    vm.prank(manager);
    distributor.setBotRoleAdmin();
  }
}
