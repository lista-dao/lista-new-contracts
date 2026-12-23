// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import { IAccessControlEnumerable } from "@openzeppelin/contracts/access/extensions/IAccessControlEnumerable.sol";

import { XAUTStaking } from "../../src/slisXAUE/XAUTStaking.sol";
import { XAUEAdapter } from "../../src/slisXAUE/XAUEAdapter.sol";

/**
 * @title TransferRoleSlisXAUEBsc
 * @notice Removes the deployer's DEFAULT_ADMIN_ROLE (all three proxies) and MANAGER (staking + adapter)
 *         on BNB Chain. Grants nothing: the TimeLock and the Manager Safe got their roles in
 *         deploy_slisXAUE_bsc.s.sol, and the run is refused if any of those is missing. IRREVERSIBLE.
 *
 * @dev Run AFTER whitelist + seed deposit, signed by the deployer.
 *
 * Usage:
 *   DEPLOYER_PRIVATE_KEY=<key> \
 *     forge script script/slisXAUE/deploy_slisXAUE_bsc_transferRole.s.sol:TransferRoleSlisXAUEBsc \
 *     --rpc-url bsc --broadcast -vvvv
 */
contract TransferRoleSlisXAUEBsc is Script {
  bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
  bytes32 public constant MANAGER = keccak256("MANAGER");

  // Production custody, granted at deploy
  address public constant ADMIN = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253; // 24h TimeLock
  address public constant MANAGER_MULTISIG = 0x8d388136d578dCD791D081c6042284CED6d9B0c6; // Manager Safe

  // TODO: fill in after deploy_slisXAUE_bsc. Left as address(0) so an unset run is blocked.
  address public constant SLISXAUE = address(0);
  address public constant STAKING = address(0);
  address public constant ADAPTER = address(0);

  function run() public {
    uint256 deployerPk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);

    _preflight(SLISXAUE, STAKING, ADAPTER);

    console.log("Deployer (renouncing):", deployer);
    console.log("Remaining DEFAULT_ADMIN:", ADMIN);
    console.log("Remaining MANAGER:", MANAGER_MULTISIG);

    vm.startBroadcast(deployerPk);
    _renounce(SLISXAUE, STAKING, ADAPTER, deployer);
    vm.stopBroadcast();

    _verify(SLISXAUE, STAKING, ADAPTER);
    console.log("Done. Each proxy has exactly one admin (TimeLock) and one manager (Safe).");
  }

  function _preflight(address slisXAUE, address staking, address adapter) internal view {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    require(slisXAUE != address(0) && staking != address(0) && adapter != address(0), "proxy unset");

    // The three proxies must belong to one deployment.
    require(address(XAUTStaking(staking).slisXAUE()) == slisXAUE, "staking slisXAUE");
    require(XAUTStaking(staking).adapter() == adapter, "staking adapter");
    require(XAUEAdapter(adapter).staking() == staking, "adapter staking");
    require(XAUEAdapter(adapter).slisXAUE() == slisXAUE, "adapter slisXAUE");

    // Custody must already be in place, or renouncing would orphan the proxies.
    _requireHeld(slisXAUE, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireHeld(staking, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireHeld(staking, MANAGER, MANAGER_MULTISIG);
    _requireHeld(adapter, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireHeld(adapter, MANAGER, MANAGER_MULTISIG);
  }

  /// @dev SlisXAUE has no MANAGER.
  function _renounce(address slisXAUE, address staking, address adapter, address deployer) internal {
    IAccessControlEnumerable(slisXAUE).renounceRole(DEFAULT_ADMIN_ROLE, deployer);
    IAccessControlEnumerable(staking).renounceRole(MANAGER, deployer);
    IAccessControlEnumerable(staking).renounceRole(DEFAULT_ADMIN_ROLE, deployer);
    IAccessControlEnumerable(adapter).renounceRole(MANAGER, deployer);
    IAccessControlEnumerable(adapter).renounceRole(DEFAULT_ADMIN_ROLE, deployer);
  }

  function _verify(address slisXAUE, address staking, address adapter) internal view {
    _requireSole(slisXAUE, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireSole(staking, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireSole(staking, MANAGER, MANAGER_MULTISIG);
    _requireSole(adapter, DEFAULT_ADMIN_ROLE, ADMIN);
    _requireSole(adapter, MANAGER, MANAGER_MULTISIG);
  }

  function _requireHeld(address proxy, bytes32 role, address holder) private view {
    require(IAccessControlEnumerable(proxy).hasRole(role, holder), "custody role missing");
  }

  function _requireSole(address proxy, bytes32 role, address holder) private view {
    IAccessControlEnumerable ac = IAccessControlEnumerable(proxy);
    require(ac.getRoleMemberCount(role) == 1 && ac.getRoleMember(role, 0) == holder, "unexpected role holder");
  }
}
