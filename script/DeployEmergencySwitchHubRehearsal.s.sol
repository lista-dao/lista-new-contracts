// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import { Script } from "forge-std/Script.sol";
import { Upgrades } from "openzeppelin-foundry-upgrades/Upgrades.sol";
import { EmergencySwitchHub } from "../src/emergencySwitchHub/EmergencySwitchHub.sol";
import { PausableMock } from "../src/emergencySwitchHub/PausableMock.sol";

/**
 * @dev Deploys the rehearsal EmergencySwitchHub on Robinhood Chain together with its
 *      PausableMock targets (Moolah, LiquidationVault), registers them, then hands the
 *      roles over so the end state matches the BSC / Ethereum rehearsal hubs:
 *        DEFAULT_ADMIN = Robinhood timelock (same admin as the production hub)
 *        MANAGER       = PAUSER = 0xEEfe... Safe (same on every chain)
 *      The deployer only holds DEFAULT_ADMIN / MANAGER during the script and renounces both.
 */
contract DeployEmergencySwitchHubRehearsalScript is Script {
  address constant ADMIN = 0x28C7783e9F1DD7ec9ccb1939a78D0F3c3785DB41;
  address constant MANAGER = 0xEEfebb1546d88EA0909435DF6f615084DD3c5Bd8;
  address constant PAUSER = 0xEEfebb1546d88EA0909435DF6f615084DD3c5Bd8;

  bytes32 constant DEFAULT_ADMIN_ROLE = 0x00;
  bytes32 constant MANAGER_ROLE = keccak256("MANAGER");
  bytes32 constant PAUSER_ROLE = keccak256("PAUSER");

  /**
   * @dev Run the script
   * robinhood (4663):
   * forge script script/DeployEmergencySwitchHubRehearsal.s.sol --rpc-url $RPC_URL_4663 --broadcast -vvv
   */
  function run() public {
    require(block.chainid == 4663, "Robinhood Chain only");

    uint256 deployerPrivateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
    address deployer = vm.addr(deployerPrivateKey);
    console.log("Deployer: %s", deployer);

    vm.startBroadcast(deployerPrivateKey);
    address proxy = Upgrades.deployUUPSProxy(
      "EmergencySwitchHub.sol",
      abi.encodeCall(EmergencySwitchHub.initialize, (deployer, deployer, PAUSER))
    );
    EmergencySwitchHub hub = EmergencySwitchHub(proxy);

    address[] memory mocks = new address[](2);
    mocks[0] = address(new PausableMock("Moolah", proxy));
    mocks[1] = address(new PausableMock("LiquidationVault", proxy));
    hub.addPausableContracts(mocks);

    hub.grantRole(MANAGER_ROLE, MANAGER);
    hub.grantRole(DEFAULT_ADMIN_ROLE, ADMIN);
    hub.renounceRole(MANAGER_ROLE, deployer);
    hub.renounceRole(DEFAULT_ADMIN_ROLE, deployer);
    vm.stopBroadcast();

    _check(hub, mocks);

    console.log("EmergencySwitchHub proxy address: %s", proxy);
    console.log("EmergencySwitchHub impl address: %s", Upgrades.getImplementationAddress(proxy));
    console.log("PausableMock Moolah: %s", mocks[0]);
    console.log("PausableMock LiquidationVault: %s", mocks[1]);
  }

  function _check(EmergencySwitchHub hub, address[] memory mocks) internal view {
    _checkRole(hub, DEFAULT_ADMIN_ROLE, ADMIN);
    _checkRole(hub, MANAGER_ROLE, MANAGER);
    _checkRole(hub, PAUSER_ROLE, PAUSER);

    address[] memory registered = hub.getPausableContracts();
    require(registered.length == mocks.length, "registry length");
    for (uint256 i = 0; i < mocks.length; i++) {
      require(registered[i] == mocks[i], "registry mismatch");
      require(PausableMock(mocks[i]).emergencySwitchHub() == address(hub), "mock hub mismatch");
      require(!PausableMock(mocks[i]).paused(), "mock paused");
    }
  }

  function _checkRole(EmergencySwitchHub hub, bytes32 role, address expected) internal view {
    require(hub.getRoleMemberCount(role) == 1, "role member count");
    require(hub.getRoleMember(role, 0) == expected, "role member");
  }
}
