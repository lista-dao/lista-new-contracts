// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import { LisUSD } from "../../src/cdp/LisUSD.sol";

/// @title DeployLisUSDImplBsc
/// @notice BSC mainnet: deploy a new implementation (logic contract, no proxy) of LisUSD.
///         This script ONLY deploys the logic contract; it does NOT touch the proxy or any role.
///
///         lisUSD (`0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5`) is an OpenZeppelin v4
///         TransparentUpgradeableProxy. It is NOT UUPS: the upgrade goes through the ProxyAdmin
///         (`0x1Fa3E4718168077975fF4039304CC2e19Ae58c4C`), whose owner is the 24h TimelockController
///         (`0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253`).
///
///         The new implementation keeps the roles in a new `wards` mapping and never reads the
///         former one, so NO account holds a role right after the upgrade. The roles are granted
///         again in the same Timelock batch, schedule -> (24h) -> execute:
///             ProxyAdmin  upgrade(<lisUSD proxy>, <impl>)
///             lisUSD      rely(<Timelock>, 1)       MINTER
///             lisUSD      rely(<Manager Safe>, 2)   MANAGER
///
///         Deploy:  forge script script/cdp/deploy_lisusd_impl_bsc.s.sol:DeployLisUSDImplBsc \
///                    --rpc-url bsc --broadcast --verify -vvvv
contract DeployLisUSDImplBsc is Script {
  function run() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");

    uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    console.log("Chain ID:        ", block.chainid);
    console.log("Deployer:        ", vm.addr(pk));

    vm.startBroadcast(pk);
    LisUSD impl = new LisUSD();
    vm.stopBroadcast();

    console.log("LisUSD NEW impl: ", address(impl));
  }
}
