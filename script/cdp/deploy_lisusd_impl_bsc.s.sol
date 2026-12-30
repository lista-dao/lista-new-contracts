// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import { LisUSD } from "../../src/cdp/LisUSD.sol";

/// @dev The mainnet ProxyAdmin is OpenZeppelin v4. It has `upgrade(proxy, impl)`; the v5
///      ProxyAdmin only has `upgradeAndCall`. Only what this script calls is declared here.
interface IProxyAdminV4 {
  function owner() external view returns (address);

  function getProxyImplementation(address proxy) external view returns (address);

  function getProxyAdmin(address proxy) external view returns (address);

  function upgrade(address proxy, address implementation) external;
}

/// @title DeployLisUSDImplBsc
/// @notice BSC mainnet: deploy a new implementation (logic contract, no proxy) of LisUSD.
///         `run()` ONLY deploys the logic contract; it does NOT touch the proxy or any role.
///
///         lisUSD is an OpenZeppelin v4 TransparentUpgradeableProxy. It is NOT UUPS: the upgrade
///         goes through the ProxyAdmin (`0x1Fa3E4718168077975fF4039304CC2e19Ae58c4C`), whose owner
///         is the 24h TimelockController (`0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253`).
///
///         The new implementation keeps the roles in a new `wards` mapping (slot 9) and never
///         reads the former mapping (slot 1), so NO account holds a role right after the upgrade.
///         The roles are granted again in the same Timelock batch, schedule -> (24h) -> execute:
///             ProxyAdmin  upgrade(<lisUSD proxy>, <impl>)
///             lisUSD      rely(<Timelock>, 1)       MINTER
///             lisUSD      rely(<Manager Safe>, 2)   MANAGER
///         * Only these two accounts are granted. Any other account with a role in the former
///           mapping loses it at the upgrade.
///         * `rely` is sent by the Timelock itself, which is the hardcoded DEFAULT_ADMIN. It cannot
///           be folded into `ProxyAdmin.upgradeAndCall`: there the caller of `rely` would be the
///           ProxyAdmin, which is not an admin of lisUSD.
///         * LisUSD is built against OpenZeppelin v4 (`src/cdp/` remapping). The v4 `Initializable`
///           occupies slot 0; a v5 build would move every variable up by one slot. `replay` checks
///           the layout against the raw storage of the proxy.
///
///         Entry points:
///           run()          deploy the implementation (needs DEPLOYER_PRIVATE_KEY)
///           replay(impl)   fork-only check of a deployed implementation: runs the three calls as
///                          the Timelock and compares the state of the proxy before and after.
///                          Sends nothing, needs no key. Run it before scheduling on the Timelock.
///           dryRun()       same check against an implementation deployed on the fork only.
///                          Sends nothing, needs no key.
///
///         Deploy:  forge script script/cdp/deploy_lisusd_impl_bsc.s.sol:DeployLisUSDImplBsc \
///                    --rpc-url bsc --broadcast --verify -vvvv
///         Check:   forge script script/cdp/deploy_lisusd_impl_bsc.s.sol:DeployLisUSDImplBsc \
///                    --sig "replay(address)" <lisUSDImpl> --rpc-url bsc -vvvv
contract DeployLisUSDImplBsc is Script {
  /// @dev Live proxy, the upgrade target. NOT modified by this script.
  address constant LISUSD_PROXY = 0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5;
  address constant PROXY_ADMIN = 0x1Fa3E4718168077975fF4039304CC2e19Ae58c4C;

  address constant TIMELOCK = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;
  address constant MANAGER_SAFE = 0x8d388136d578dCD791D081c6042284CED6d9B0c6;

  uint256 constant MINTER = uint256(LisUSD.Role.MINTER); // 1
  uint256 constant MANAGER = uint256(LisUSD.Role.MANAGER); // 2

  bytes32 constant IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
  bytes32 constant ADMIN_SLOT = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);

  // LisUSD storage layout (OpenZeppelin v4 Initializable in slot 0)
  uint256 constant SLOT_DEPRECATED_WARDS = 1;
  uint256 constant SLOT_TOTAL_SUPPLY = 3;
  uint256 constant SLOT_BALANCE_OF = 4;
  uint256 constant SLOT_SUPPLY_CAP = 7;
  uint256 constant SLOT_DOMAIN_SEPARATOR = 8;
  uint256 constant SLOT_WARDS = 9;
  uint256 constant SLOT_HOLDERS = 10; // AddressSet: 2 slots, 10 and 11

  function run() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");

    uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    console.log("Chain ID:        ", block.chainid);
    console.log("Deployer:        ", vm.addr(pk));

    vm.startBroadcast(pk);
    LisUSD impl = new LisUSD();
    vm.stopBroadcast();

    _logHandOff(address(impl));
    console.log("Next: replay(lisUSDImpl), then schedule on the Timelock");
  }

  /// @notice fork-only: run the Timelock batch with an implementation that is already deployed,
  ///         and compare the state of the proxy before and after.
  function replay(address impl) public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    require(impl.code.length > 0, "implementation not deployed");
    _replayUpgrade(impl);
    _logHandOff(impl);
  }

  /// @notice fork-only: deploy the implementation on the fork and run the same check.
  function dryRun() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    _replayUpgrade(address(new LisUSD()));
  }

  function _logHandOff(address impl) internal pure {
    console.log("----------------------------------------------------");
    console.log("LisUSD NEW impl:", impl);
    console.log("  proxy:        ", LISUSD_PROXY);
    console.log("Timelock batch, in this order:");
    console.log("1. ProxyAdmin", PROXY_ADMIN);
    console.log("   upgrade(lisUSD proxy, impl)");
    console.logBytes(abi.encodeCall(IProxyAdminV4.upgrade, (LISUSD_PROXY, impl)));
    console.log("2. lisUSD rely(Timelock, 1)");
    console.logBytes(abi.encodeCall(LisUSD.rely, (TIMELOCK, MINTER)));
    console.log("3. lisUSD rely(Manager Safe, 2)");
    console.logBytes(abi.encodeCall(LisUSD.rely, (MANAGER_SAFE, MANAGER)));
  }

  function _replayUpgrade(address impl) internal {
    IProxyAdminV4 proxyAdmin = IProxyAdminV4(PROXY_ADMIN);
    LisUSD lisUSD = LisUSD(LISUSD_PROXY);

    // --- the proxy is a transparent proxy behind the v4 ProxyAdmin owned by the Timelock ---
    require(_addr(LISUSD_PROXY, ADMIN_SLOT) == PROXY_ADMIN, "ProxyAdmin is not the admin of the proxy");
    require(proxyAdmin.getProxyAdmin(LISUSD_PROXY) == PROXY_ADMIN, "ProxyAdmin: getProxyAdmin");
    require(proxyAdmin.owner() == TIMELOCK, "Timelock is not the owner of the ProxyAdmin");
    address oldImpl = _addr(LISUSD_PROXY, IMPL_SLOT);
    require(proxyAdmin.getProxyImplementation(LISUSD_PROXY) == oldImpl, "ProxyAdmin: getProxyImplementation");
    require(oldImpl != impl, "implementation is already live");

    // --- the new implementation ---
    require(LisUSD(impl).DEFAULT_ADMIN() == TIMELOCK, "impl: DEFAULT_ADMIN is not the Timelock");
    // OpenZeppelin v4 Initializable: `_initialized` is the lowest byte of slot 0, 255 once disabled
    require(uint256(vm.load(impl, bytes32(0))) == 255, "impl: initializers not disabled, or not an OZ v4 build");

    // --- before: the two accounts hold their roles in the former mapping, the new slots are empty ---
    require(lisUSD.wards(TIMELOCK) == MINTER, "before: Timelock is not a MINTER");
    require(lisUSD.wards(MANAGER_SAFE) == MANAGER, "before: Manager Safe is not a MANAGER");
    require(_formerWards(TIMELOCK) == MINTER && _formerWards(MANAGER_SAFE) == MANAGER, "former wards: slot 1");
    for (uint256 slot = SLOT_WARDS; slot <= SLOT_HOLDERS + 1; ++slot) {
      require(vm.load(LISUSD_PROXY, bytes32(slot)) == bytes32(0), "before: new storage slot is not empty");
    }
    require(_mappingSlot(TIMELOCK, SLOT_WARDS) == 0 && _mappingSlot(MANAGER_SAFE, SLOT_WARDS) == 0, "before: slot 9");

    bytes32 rawBefore = _rawState();
    bytes32 viewBefore = _viewState(lisUSD);

    // --- the Timelock batch ---
    vm.startPrank(TIMELOCK);
    proxyAdmin.upgrade(LISUSD_PROXY, impl);
    require(lisUSD.wards(TIMELOCK) == 0 && lisUSD.wards(MANAGER_SAFE) == 0, "upgrade alone must leave no role");
    lisUSD.rely(TIMELOCK, MINTER);
    lisUSD.rely(MANAGER_SAFE, MANAGER);
    vm.stopPrank();

    // --- after: implementation, storage and roles ---
    require(_addr(LISUSD_PROXY, IMPL_SLOT) == impl, "implementation not set");
    require(_addr(LISUSD_PROXY, ADMIN_SLOT) == PROXY_ADMIN, "proxy admin changed");
    require(_rawState() == rawBefore, "storage slots 0-8 changed by the upgrade");
    require(_viewState(lisUSD) == viewBefore, "token state changed by the upgrade");

    // the getters of the new implementation read the slots the live data sits in
    require(lisUSD.totalSupply() == uint256(vm.load(LISUSD_PROXY, bytes32(SLOT_TOTAL_SUPPLY))), "layout: totalSupply");
    require(lisUSD.supplyCap() == uint256(vm.load(LISUSD_PROXY, bytes32(SLOT_SUPPLY_CAP))), "layout: supplyCap");
    require(
      lisUSD.DOMAIN_SEPARATOR() == vm.load(LISUSD_PROXY, bytes32(SLOT_DOMAIN_SEPARATOR)),
      "layout: DOMAIN_SEPARATOR"
    );
    require(lisUSD.balanceOf(MANAGER_SAFE) == _mappingSlot(MANAGER_SAFE, SLOT_BALANCE_OF), "layout: balanceOf");

    require(lisUSD.wards(TIMELOCK) == MINTER, "after: Timelock is not a MINTER");
    require(lisUSD.wards(MANAGER_SAFE) == MANAGER, "after: Manager Safe is not a MANAGER");
    require(_mappingSlot(TIMELOCK, SLOT_WARDS) == MINTER, "after: wards is not in slot 9");
    address[] memory holders = lisUSD.holders();
    require(holders.length == 2 && holders[0] == TIMELOCK && holders[1] == MANAGER_SAFE, "after: holders");
    // the former mapping is left as it was and is not read any more
    require(_formerWards(TIMELOCK) == MINTER && _formerWards(MANAGER_SAFE) == MANAGER, "former wards changed");

    _checkBehaviour(lisUSD, impl);

    console.log("Upgrade replay on the fork: OK (state unchanged, holders = Timelock, Manager Safe)");
  }

  /// @dev the roles work after the batch, and an account without a role is refused
  function _checkBehaviour(LisUSD lisUSD, address impl) internal {
    address stranger = address(0xBEEF);
    uint256 supply = lisUSD.totalSupply();
    uint256 cap = lisUSD.supplyCap();

    vm.prank(MANAGER_SAFE);
    lisUSD.setSupplyCap(supply + 1);
    vm.prank(TIMELOCK);
    lisUSD.mint(stranger, 1);
    require(lisUSD.totalSupply() == supply + 1 && lisUSD.balanceOf(stranger) == 1, "MINTER cannot mint");
    vm.prank(stranger);
    lisUSD.burn(stranger, 1);
    vm.prank(MANAGER_SAFE);
    lisUSD.setSupplyCap(cap);
    require(lisUSD.totalSupply() == supply && lisUSD.supplyCap() == cap, "behaviour check left a trace");

    vm.startPrank(stranger);
    vm.expectRevert("LisUSD/not-authorized-minter");
    lisUSD.mint(stranger, 1);
    vm.expectRevert("LisUSD/not-authorized-manager");
    lisUSD.setSupplyCap(cap);
    vm.expectRevert("LisUSD/not-authorized-admin");
    lisUSD.rely(stranger, MINTER);
    vm.expectRevert("LisUSD/not-authorized-admin");
    lisUSD.deny(TIMELOCK);
    vm.expectRevert("Initializable: contract is already initialized");
    lisUSD.initialize(56, "lisUSD", 0);
    vm.expectRevert("Initializable: contract is already initialized");
    LisUSD(impl).initialize(56, "lisUSD", 0);
    vm.stopPrank();
  }

  function _addr(address target, bytes32 slot) internal view returns (address) {
    return address(uint160(uint256(vm.load(target, slot))));
  }

  /// @dev value of `mapping(address => uint)` at `slot` of the proxy for `key`
  function _mappingSlot(address key, uint256 slot) internal view returns (uint256) {
    return uint256(vm.load(LISUSD_PROXY, keccak256(abi.encode(key, slot))));
  }

  function _formerWards(address guy) internal view returns (uint256) {
    return _mappingSlot(guy, SLOT_DEPRECATED_WARDS);
  }

  /// @dev storage slots 0-8 of the proxy: everything declared before the new `wards`
  function _rawState() internal view returns (bytes32) {
    bytes32[9] memory slots;
    for (uint256 i = 0; i < 9; ++i) {
      slots[i] = vm.load(LISUSD_PROXY, bytes32(i));
    }
    return keccak256(abi.encode(slots));
  }

  function _viewState(LisUSD lisUSD) internal view returns (bytes32) {
    return
      keccak256(
        abi.encode(
          lisUSD.name(),
          lisUSD.symbol(),
          lisUSD.decimals(),
          lisUSD.totalSupply(),
          lisUSD.supplyCap(),
          lisUSD.DOMAIN_SEPARATOR(),
          lisUSD.DEFAULT_ADMIN(),
          lisUSD.balanceOf(MANAGER_SAFE),
          lisUSD.balanceOf(0x37DB1AE9B24055D1F9fE973Aea40B7EB2995D0Bf), // LisUSDPoolSet
          lisUSD.nonces(MANAGER_SAFE)
        )
      );
  }
}
