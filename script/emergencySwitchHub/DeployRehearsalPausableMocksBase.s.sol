// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import { Script } from "forge-std/Script.sol";
import { PausableMock } from "../../src/emergencySwitchHub/PausableMock.sol";

/**
 * @dev Shared logic for the per-chain rehearsal mock deploy scripts in this folder.
 *      Deploys one PausableMock per name, bound to the rehearsal (mock-only) EmergencySwitchHub
 *      of that chain, never to the production hub. Registering the mocks on the hub (and
 *      removing the old ones) is done afterwards by the MANAGER Safe through a runbook.
 *      Broadcaster: DEPLOYER_PRIVATE_KEY if set, otherwise the --sender (signer flow, see
 *      DeployEmergencySwitchHubRehearsal.s.sol). No other input, no FFI.
 */
abstract contract DeployRehearsalPausableMocksBase is Script {
  function _deploy(uint256 chainId, address hub, string[] memory names) internal {
    require(block.chainid == chainId, "wrong chain");

    uint256 deployerPrivateKey = vm.envOr("DEPLOYER_PRIVATE_KEY", uint256(0));
    if (deployerPrivateKey != 0) vm.startBroadcast(deployerPrivateKey);
    else vm.startBroadcast(); // msg.sender is the broadcasting --sender
    console.log("Deployer: %s", deployerPrivateKey != 0 ? vm.addr(deployerPrivateKey) : msg.sender);
    console.log("Chain id: %s", block.chainid);
    console.log("Rehearsal EmergencySwitchHub: %s", hub);

    address[] memory mocks = new address[](names.length);
    for (uint256 i = 0; i < names.length; i++) {
      mocks[i] = address(new PausableMock(names[i], hub));
    }
    vm.stopBroadcast();

    for (uint256 i = 0; i < names.length; i++) {
      PausableMock mock = PausableMock(mocks[i]);
      require(keccak256(bytes(mock.name())) == keccak256(bytes(names[i])), "mock name");
      require(mock.emergencySwitchHub() == hub, "mock hub");
      require(!mock.paused(), "mock paused");
      console.log("%s: %s", names[i], mocks[i]);
    }
  }
}
