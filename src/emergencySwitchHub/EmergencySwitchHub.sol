// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { EnumerableSet } from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import "./interface/IPausable.sol";
import "./interface/ITimelock.sol";

/**
 * @title Emergency Switch Hub
 * @author Lista
 * @dev pause specific contracts, or cancel queued timelock operations, in case of emergency.
 *      The hub keeps no registry: it can pause any contract that grants it the pausing role, and
 *      cancel on any timelock that grants it CANCELLER_ROLE.
 */
contract EmergencySwitchHub is AccessControlEnumerableUpgradeable, UUPSUpgradeable {
  bytes32 public constant MANAGER = keccak256("MANAGER");
  bytes32 public constant PAUSER = keccak256("PAUSER");

  /// @dev deprecated and unused, kept only to preserve the storage layout of deployed proxies
  EnumerableSet.AddressSet private pausableContracts;

  /// @custom:oz-upgrades-unsafe-allow constructor
  constructor() {
    _disableInitializers();
  }

  /**
   * @dev Initialize the contract
   * @param _admin address
   * @param _manager address
   * @param _pauser address
   */
  function initialize(address _admin, address _manager, address _pauser) public initializer {
    require(_admin != address(0), "admin is the zero address");
    require(_manager != address(0), "manager is the zero address");
    require(_pauser != address(0), "pauser is the zero address");

    __AccessControl_init();
    __UUPSUpgradeable_init();

    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    _grantRole(MANAGER, _manager);
    _grantRole(PAUSER, _pauser);

    // set PAUSER's role admin to MANAGER
    // MANAGER can add/remove PAUSERs
    _setRoleAdmin(PAUSER, MANAGER);
  }

  /**
   * @dev Pause specific contracts, skipping those already paused.
   *      Reverts as a whole if any of them cannot be paused by the hub.
   * @param contracts addresses of contracts to be paused
   */
  function pauseContracts(address[] calldata contracts) external onlyRole(PAUSER) {
    for (uint i = 0; i < contracts.length; i++) {
      IPausable pausable = IPausable(contracts[i]);
      if (!pausable.paused()) {
        pausable.pause();
      }
    }
  }

  /**
   * @dev Unpause specific contracts, skipping those not paused.
   *      Reverts as a whole if any of them cannot be unpaused by the hub.
   * @param contracts addresses of contracts to be unpaused
   */
  function unpauseContracts(address[] calldata contracts) external onlyRole(MANAGER) {
    for (uint i = 0; i < contracts.length; i++) {
      IPausable pausable = IPausable(contracts[i]);
      if (pausable.paused()) {
        pausable.unpause();
      }
    }
  }

  /**
   * @dev Cancel a queued timelock operation
   * @param timelock address of the timelock, which must have granted CANCELLER_ROLE to the hub
   * @param id operation id
   */
  function cancel(address timelock, bytes32 id) external onlyRole(PAUSER) {
    ITimelock(timelock).cancel(id);
  }

  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}
}
