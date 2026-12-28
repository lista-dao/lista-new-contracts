// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import { EmergencySwitchHub } from "../../src/emergencySwitchHub/EmergencySwitchHub.sol";

/// @title DeployEmergencySwitchHubImpl
/// @notice Deploys a new EmergencySwitchHub implementation (logic contract, no proxy) on the chain of
///         --rpc-url. It does NOT touch any proxy: the upgrade is a separate upgradeToAndCall(<impl>, "")
///         by each hub's DEFAULT_ADMIN (the Admin TimeLock). Run once per chain (BSC, Ethereum, Robinhood).
///
///         forge script script/emergencySwitchHub/DeployEmergencySwitchHubImpl.s.sol:DeployEmergencySwitchHubImpl \
///           --rpc-url <rpc> --broadcast --verify -vvv
contract DeployEmergencySwitchHubImpl is Script {
  function run() external returns (address impl) {
    uint256 deployerPrivateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
    console.log("Chain id: %s", block.chainid);
    console.log("Deployer: %s", vm.addr(deployerPrivateKey));

    vm.startBroadcast(deployerPrivateKey);
    impl = address(new EmergencySwitchHub());
    vm.stopBroadcast();

    console.log("EmergencySwitchHub impl: %s", impl);
  }
}
