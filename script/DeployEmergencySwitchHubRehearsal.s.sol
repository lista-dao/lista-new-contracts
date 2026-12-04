// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import { Script } from "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { EmergencySwitchHub } from "../src/emergencySwitchHub/EmergencySwitchHub.sol";
import { PausableMock } from "../src/emergencySwitchHub/PausableMock.sol";

/**
 * @dev Deploys the rehearsal EmergencySwitchHub on Robinhood Chain together with its
 *      PausableMock targets (Moolah, LiquidationVault), registers them, then hands the
 *      roles over so the end state matches the BSC / Ethereum rehearsal hubs:
 *        DEFAULT_ADMIN = Robinhood timelock (same admin as the production hub)
 *        MANAGER       = PAUSER = 0xEEfe... Safe (same on every chain)
 *      The deployer only holds DEFAULT_ADMIN / MANAGER during the script and renounces both.
 *
 *      Signer-compatible: the broadcaster is the --sender (e.g. the
 *      TG signer flow with --unlocked), and no FFI is needed (the impl and the ERC1967Proxy are
 *      deployed explicitly instead of through openzeppelin-foundry-upgrades).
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
   * forge script script/DeployEmergencySwitchHubRehearsal.s.sol --rpc-url $RPC_URL_4663 --sender <deployer> --broadcast -vvv
   */
  function run() public {
    require(block.chainid == 4663, "Robinhood Chain only");

    vm.startBroadcast();
    // With vm.startBroadcast() and no argument, msg.sender is the broadcasting --sender.
    address deployer = msg.sender;
    console.log("Deployer: %s", deployer);

    // Impl + proxy with atomic init: no window in which the proxy is uninitialised.
    address impl = address(new EmergencySwitchHub());
    address proxy = address(
      new ERC1967Proxy(impl, abi.encodeCall(EmergencySwitchHub.initialize, (deployer, deployer, PAUSER)))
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

    _check(hub, impl, mocks);

    console.log("EmergencySwitchHub proxy address: %s", proxy);
    console.log("EmergencySwitchHub impl address: %s", impl);
    console.log("PausableMock Moolah: %s", mocks[0]);
    console.log("PausableMock LiquidationVault: %s", mocks[1]);
  }

  function _check(EmergencySwitchHub hub, address impl, address[] memory mocks) internal view {
    bytes32 implSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    require(address(uint160(uint256(vm.load(address(hub), implSlot)))) == impl, "impl slot");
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
