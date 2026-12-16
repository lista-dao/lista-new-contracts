// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface ITimelock {
  function cancel(bytes32 id) external;
}
