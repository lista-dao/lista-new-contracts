// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { DeployRehearsalPausableMocksBase } from "./DeployRehearsalPausableMocksBase.s.sol";

/**
 * @dev Ethereum (1): MockLending, MockListaOFT, MockLiquidationVault, MockPublicLiquidator, MockXAUTStaking
 * forge script script/emergencySwitchHub/DeployRehearsalPausableMocksETH.s.sol --rpc-url $ETH_RPC --broadcast --verify -vvv
 */
contract DeployRehearsalPausableMocksETHScript is DeployRehearsalPausableMocksBase {
  address constant REHEARSAL_HUB = 0xE2300e096E0878E1D7442Ce7D25866ce2F7f98f8;

  function run() public {
    string[] memory names = new string[](5);
    names[0] = "MockLending";
    names[1] = "MockListaOFT";
    names[2] = "MockLiquidationVault";
    names[3] = "MockPublicLiquidator";
    names[4] = "MockXAUTStaking";
    _deploy(1, REHEARSAL_HUB, names);
  }
}
