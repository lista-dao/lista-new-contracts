// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { DeployRehearsalPausableMocksBase } from "./DeployRehearsalPausableMocksBase.s.sol";

/**
 * @dev BSC (56): MockLending, MockStaking, MockLiquidationVault, MockPublicLiquidator, MockListaOFTAdaptorV2
 * forge script script/emergencySwitchHub/DeployRehearsalPausableMocksBSC.s.sol --rpc-url $BSC_RPC --broadcast --verify -vvv
 */
contract DeployRehearsalPausableMocksBSCScript is DeployRehearsalPausableMocksBase {
  address constant REHEARSAL_HUB = 0x1C83FDCd8eC1b879e86F828cBf1ACd090219096B;

  function run() public {
    string[] memory names = new string[](5);
    names[0] = "MockLending";
    names[1] = "MockStaking";
    names[2] = "MockLiquidationVault";
    names[3] = "MockPublicLiquidator";
    names[4] = "MockListaOFTAdaptorV2";
    _deploy(56, REHEARSAL_HUB, names);
  }
}
