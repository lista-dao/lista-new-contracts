// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { DeployRehearsalPausableMocksBase } from "./DeployRehearsalPausableMocksBase.s.sol";

/**
 * @dev Robinhood Chain (4663): MockLending, MockLiquidationVault, MockPublicLiquidator
 * forge script script/emergencySwitchHub/DeployRehearsalPausableMocksRobinhood.s.sol --rpc-url $RPC_URL_4663 --broadcast -vvv
 */
contract DeployRehearsalPausableMocksRobinhoodScript is DeployRehearsalPausableMocksBase {
  address constant REHEARSAL_HUB = 0x9789e7927e6b0B34f8076f5A9314f5144136883A;

  function run() public {
    string[] memory names = new string[](3);
    names[0] = "MockLending";
    names[1] = "MockLiquidationVault";
    names[2] = "MockPublicLiquidator";
    _deploy(4663, REHEARSAL_HUB, names);
  }
}
