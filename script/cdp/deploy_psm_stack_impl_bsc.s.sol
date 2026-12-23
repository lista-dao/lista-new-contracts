// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import { LisUSDPoolSet } from "../../src/cdp/psm/LisUSDPoolSet.sol";
import { PSM } from "../../src/cdp/psm/PSM.sol";
import { VaultManager } from "../../src/cdp/psm/VaultManager.sol";

interface IUpgradeableV4 {
  function upgradeTo(address newImplementation) external;

  function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;

  function getRoleAdmin(bytes32 role) external view returns (bytes32);

  function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @title DeployPsmStackImplBsc
/// @notice BSC mainnet: deploy new implementations (logic contracts, no proxy) of LisUSDPoolSet,
///         PSM and VaultManager. `run()` ONLY deploys the logic contracts; it does NOT touch the
///         proxies or any role/state.
///
///         The upgrades are separate DEFAULT_ADMIN actions behind the 24h TimelockController
///         (`0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253`), schedule -> (24h) -> execute:
///             LisUSDPoolSet  upgradeToAndCall(<impl>, abi.encodeCall(LisUSDPoolSet.setBotRoleAdmin, ()))
///             VaultManager   upgradeToAndCall(<impl>, abi.encodeCall(VaultManager.setBotRoleAdmin, ()))
///             PSM            upgradeTo(<impl>)
///         * setBotRoleAdmin() sets MANAGER as the admin of the BOT role. Call it ATOMICALLY via
///           upgradeToAndCall.
///         * PSM takes upgradeTo. These contracts are on OpenZeppelin v4, where upgradeToAndCall
///           always delegatecalls the new implementation, and PSM has no fallback to take empty
///           calldata, so upgradeToAndCall(<impl>, "") reverts.
///
///         Entry points:
///           run()                      deploy the three implementations (needs DEPLOYER_PRIVATE_KEY)
///           replay(poolSet, psm, vm)   fork-only check of deployed implementations: runs the three
///                                      upgrades as the Timelock and compares the state of every
///                                      proxy before and after. Sends nothing, needs no key. Run it
///                                      before scheduling on the Timelock.
///           dryRun()                   same check against implementations deployed on the fork
///                                      only. Sends nothing, needs no key.
///
///         Deploy:  forge script script/cdp/deploy_psm_stack_impl_bsc.s.sol:DeployPsmStackImplBsc \
///                    --rpc-url bsc --broadcast --verify -vvvv
///         Check:   forge script script/cdp/deploy_psm_stack_impl_bsc.s.sol:DeployPsmStackImplBsc \
///                    --sig "replay(address,address,address)" <poolSetImpl> <psmImpl> <vaultManagerImpl> \
///                    --rpc-url bsc -vvvv
contract DeployPsmStackImplBsc is Script {
  /// @dev Live proxies, the upgrade targets. NOT modified by this script.
  address constant LISUSD_POOL_SET_PROXY = 0x37DB1AE9B24055D1F9fE973Aea40B7EB2995D0Bf;
  address constant PSM_USDT_PROXY = 0xaa57F36DD5Ef2aC471863ec46277f976f272eC0c;
  address constant VAULT_MANAGER_USDT_PROXY = 0x5763DDeB60c82684F3D0098aEa5076C0Da972ec7;

  address constant TIMELOCK = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;

  bytes32 constant BOT = keccak256("BOT");
  bytes32 constant MANAGER = keccak256("MANAGER");
  bytes32 constant IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

  function run() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");

    uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    console.log("Chain ID:        ", block.chainid);
    console.log("Deployer:        ", vm.addr(pk));

    vm.startBroadcast(pk);
    LisUSDPoolSet poolSetImpl = new LisUSDPoolSet();
    PSM psmImpl = new PSM();
    VaultManager vaultManagerImpl = new VaultManager();
    vm.stopBroadcast();

    _logHandOff(address(poolSetImpl), address(psmImpl), address(vaultManagerImpl));
    console.log("Next: replay(poolSetImpl, psmImpl, vaultManagerImpl), then schedule on the Timelock");
  }

  /// @notice fork-only: run the three upgrades as the Timelock with implementations that are
  ///         already deployed, and compare the state of every proxy before and after.
  function replay(address poolSetImpl, address psmImpl, address vaultManagerImpl) public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    require(
      poolSetImpl.code.length > 0 && psmImpl.code.length > 0 && vaultManagerImpl.code.length > 0,
      "implementation not deployed"
    );
    _replayUpgrades(poolSetImpl, psmImpl, vaultManagerImpl);
    _logHandOff(poolSetImpl, psmImpl, vaultManagerImpl);
  }

  /// @notice fork-only: deploy the implementations on the fork and run the same check.
  function dryRun() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    _replayUpgrades(address(new LisUSDPoolSet()), address(new PSM()), address(new VaultManager()));
  }

  function _setBotRoleAdminCall() internal pure returns (bytes memory data) {
    data = abi.encodeCall(LisUSDPoolSet.setBotRoleAdmin, ());
    require(
      keccak256(data) == keccak256(abi.encodeCall(VaultManager.setBotRoleAdmin, ())),
      "setBotRoleAdmin selector differs"
    );
  }

  function _logHandOff(address poolSetImpl, address psmImpl, address vaultManagerImpl) internal pure {
    console.log("----------------------------------------------------");
    console.log("LisUSDPoolSet NEW impl:", poolSetImpl);
    console.log("  proxy:               ", LISUSD_POOL_SET_PROXY);
    console.log("  Timelock call:        upgradeToAndCall(impl, setBotRoleAdmin calldata)");
    console.log("VaultManager NEW impl: ", vaultManagerImpl);
    console.log("  proxy:               ", VAULT_MANAGER_USDT_PROXY);
    console.log("  Timelock call:        upgradeToAndCall(impl, setBotRoleAdmin calldata)");
    console.log("PSM NEW impl:          ", psmImpl);
    console.log("  proxy:               ", PSM_USDT_PROXY);
    console.log("  Timelock call:        upgradeTo(impl)");
    console.log("setBotRoleAdmin calldata:");
    console.logBytes(_setBotRoleAdminCall());
  }

  function _replayUpgrades(address poolSetImpl, address psmImpl, address vaultManagerImpl) internal {
    require(
      IUpgradeableV4(LISUSD_POOL_SET_PROXY).hasRole(bytes32(0), TIMELOCK) &&
        IUpgradeableV4(PSM_USDT_PROXY).hasRole(bytes32(0), TIMELOCK) &&
        IUpgradeableV4(VAULT_MANAGER_USDT_PROXY).hasRole(bytes32(0), TIMELOCK),
      "Timelock is not DEFAULT_ADMIN on every proxy"
    );

    bytes memory setBotRoleAdmin = _setBotRoleAdminCall();
    bytes32 poolSetBefore = _poolSetState();
    bytes32 psmBefore = _psmState();
    bytes32 vaultManagerBefore = _vaultManagerState();

    vm.startPrank(TIMELOCK);
    IUpgradeableV4(LISUSD_POOL_SET_PROXY).upgradeToAndCall(poolSetImpl, setBotRoleAdmin);
    IUpgradeableV4(VAULT_MANAGER_USDT_PROXY).upgradeToAndCall(vaultManagerImpl, setBotRoleAdmin);
    IUpgradeableV4(PSM_USDT_PROXY).upgradeTo(psmImpl);
    vm.stopPrank();

    require(_impl(LISUSD_POOL_SET_PROXY) == poolSetImpl, "LisUSDPoolSet: implementation not set");
    require(_impl(VAULT_MANAGER_USDT_PROXY) == vaultManagerImpl, "VaultManager: implementation not set");
    require(_impl(PSM_USDT_PROXY) == psmImpl, "PSM: implementation not set");

    require(_poolSetState() == poolSetBefore, "LisUSDPoolSet: state changed by the upgrade");
    require(_psmState() == psmBefore, "PSM: state changed by the upgrade");
    require(_vaultManagerState() == vaultManagerBefore, "VaultManager: state changed by the upgrade");

    require(IUpgradeableV4(LISUSD_POOL_SET_PROXY).getRoleAdmin(BOT) == MANAGER, "LisUSDPoolSet: BOT admin");
    require(IUpgradeableV4(VAULT_MANAGER_USDT_PROXY).getRoleAdmin(BOT) == MANAGER, "VaultManager: BOT admin");

    // current on-chain values sit inside the new bounds
    LisUSDPoolSet poolSet = LisUSDPoolSet(LISUSD_POOL_SET_PROXY);
    require(poolSet.duty() >= poolSet.RATE_SCALE() && poolSet.duty() <= poolSet.maxDuty(), "duty out of range");
    require(poolSet.maxDuty() <= poolSet.MAX_DUTY_CEILING(), "maxDuty above the ceiling");
    require(poolSet.withdrawDelay() <= poolSet.MAX_WITHDRAW_DELAY(), "withdrawDelay too long");

    console.log("Upgrade replay on the fork: OK (state unchanged, BOT admin = MANAGER)");
  }

  function _impl(address proxy) internal view returns (address) {
    return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
  }

  function _poolSetState() internal view returns (bytes32) {
    LisUSDPoolSet p = LisUSDPoolSet(LISUSD_POOL_SET_PROXY);
    return
      keccak256(
        abi.encode(
          p.lisUSD(),
          p.name(),
          p.symbol(),
          p.totalSupply(),
          p.rate(),
          p.lastUpdate(),
          p.duty(),
          p.maxDuty(),
          p.earnPool(),
          p.maxAmount(),
          p.withdrawDelay(),
          p.paused()
        )
      );
  }

  function _psmState() internal view returns (bytes32) {
    PSM p = PSM(PSM_USDT_PROXY);
    return
      keccak256(
        abi.encode(
          p.vaultManager(),
          p.token(),
          p.feeReceiver(),
          p.lisUSD(),
          p.sellFee(),
          p.buyFee(),
          p.dailyLimit(),
          p.minSell(),
          p.minBuy(),
          p.fees(),
          p.paused()
        )
      );
  }

  function _vaultManagerState() internal view returns (bytes32) {
    VaultManager v = VaultManager(VAULT_MANAGER_USDT_PROXY);
    (address adapter0, bool active0, uint256 point0) = v.adapters(0);
    return keccak256(abi.encode(v.psm(), v.token(), adapter0, active0, point0, v.getTotalNetDepositAmount()));
  }
}
