// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import { AsterRewards } from "../src/lisaster/AsterRewards.sol";
import { AsterVault } from "../src/lisaster/AsterVault.sol";
import { LisAsterStaking } from "../src/lisaster/LisAsterStaking.sol";
import { LisAsterDistributor } from "../src/lisaster/LisAsterDistributor.sol";
import { LendingRewardsDistributor } from "../src/LendingRewardsDistributor.sol";
import { LendingRewardsDistributorV2 } from "../src/LendingRewardsDistributorV2.sol";
import { RewardsRouter } from "../src/RewardsRouter.sol";
import { BpnEarnPool } from "../src/surfin/BpnEarnPool.sol";
import { SurfinAdapter } from "../src/surfin/SurfinAdapter.sol";
import { InterestDistributor } from "../src/surfin/InterestDistributor.sol";

interface IUpgradeable {
  function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;

  function getRoleAdmin(bytes32 role) external view returns (bytes32);

  function hasRole(bytes32 role, address account) external view returns (bool);

  function getRoleMember(bytes32 role, uint256 index) external view returns (address);

  function getRoleMemberCount(bytes32 role) external view returns (uint256);
}

/// @title DeployDistributorStackImplBsc
/// @notice BSC mainnet: deploy new implementations (logic contracts, no proxy) of the lisAster
///         contracts, the reward distributors and the BPN stack. `run()` ONLY deploys the logic
///         contracts; it does NOT touch the proxies or any role/state.
///
///         Implementations, in the order used by `run()` and `replay()`:
///            0 AsterRewards                 1 AsterVault            2 LisAsterStaking
///            3 LisAsterDistributor          4 LendingRewardsDistributor
///            5 LendingRewardsDistributorV2  6 RewardsRouter
///            7 BpnEarnPool                  8 SurfinAdapter         9 InterestDistributor
///
///         The upgrades are separate DEFAULT_ADMIN actions on each proxy:
///             with a BOT role   upgradeToAndCall(<impl>, abi.encodeWithSignature("setBotRoleAdmin()"))
///             AsterVault, LisAsterStaking (no BOT role)   upgradeToAndCall(<impl>, "")
///         setBotRoleAdmin() sets MANAGER as the admin of the BOT role. Call it ATOMICALLY via
///         upgradeToAndCall.
///
///         Entry points:
///           run()             deploy the 10 implementations (needs DEPLOYER_PRIVATE_KEY)
///           replay(impls)     fork-only check of deployed implementations: upgrades every proxy as
///                             its DEFAULT_ADMIN and compares the state of every proxy before and
///                             after. Sends nothing, needs no key. Run it before scheduling.
///           dryRun()          same check against implementations deployed on the fork only.
///                             Sends nothing, needs no key.
///
///         Deploy:  forge script script/deploy_distributor_stack_impl_bsc.s.sol:DeployDistributorStackImplBsc \
///                    --rpc-url bsc --broadcast --verify -vvvv
///         Check:   forge script script/deploy_distributor_stack_impl_bsc.s.sol:DeployDistributorStackImplBsc \
///                    --sig "replay(address[])" "[<impl0>,<impl1>,...,<impl9>]" --rpc-url bsc -vvvv
contract DeployDistributorStackImplBsc is Script {
  uint256 constant IMPL_COUNT = 10;

  /// @dev Live proxies, the upgrade targets. NOT modified by this script.
  address constant ASTER_REWARDS = 0x935E18A52E24746fF7b4D307012D8A82C2AB5A23;
  address constant ASTER_VAULT = 0xb3Df1b695D720dDc5906005DD5448DB160687C42;
  address constant LIS_ASTER_STAKING = 0x3D786C991452Cb7634D02b351374CB0aCC69fD71;
  address constant LIS_ASTER_DISTRIBUTOR = 0xeE545e1DB73c3Fff0FE81bad7673054706507168;
  address constant LENDING_REWARDS_DISTRIBUTOR = 0x665410ee5Ea96aa729589491bADC11E0FE163d29;
  address constant LENDING_REWARDS_DISTRIBUTOR_V2 = 0x2993E9eA76f5839A20673e1B3cf6666ab5B3aE76;
  address constant LENDING_REWARDS_DISTRIBUTOR_V2_CREDIT = 0xC003fb7485ec58a24F26abcAf7646707AbC4886C;
  address constant LENDING_REWARDS_DISTRIBUTOR_V2_LISTA_RIGHTS = 0xf17Bd72e8Bc4abbe7e8DD91B23734bfCf2832a68;
  address constant BPN_EARN_POOL = 0x85811cA91E57aD3dcD0E4c9d931687B66F0A36e6;
  address constant BPN_SURFIN_ADAPTER = 0x512f003B9F246aA8ccC727a3292A671c86E2Aa42;
  address constant BPN_INTEREST_DISTRIBUTOR = 0xFEEdE7CC8bB13734cAF3516B68Bcc8d68C44a497;

  bytes32 constant DEFAULT_ADMIN_ROLE = 0x00;
  bytes32 constant BOT = keccak256("BOT");
  bytes32 constant MANAGER = keccak256("MANAGER");
  bytes32 constant PAUSER = keccak256("PAUSER");
  bytes32 constant IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

  struct Target {
    string name;
    address proxy;
    uint256 impl; // index into the implementation list
    bool hasBot;
  }

  Target[] internal targets;

  function _routers() internal pure returns (address[8] memory) {
    return [
      0x2073DDCE6D268eBBfC541d7f5D418de9ca9d9F1F, // Rockaway Vault emission
      0x32e7883edc4BB39Ed994b34B194CAE106DD754AF, // USDC/USDT LP incentives
      0x8B0BBc465c4b148CB0B760AA54738F2320B51EF9, // Lista Rights
      0xA2E64B555c1F2C82eE32144065f9ceE33BE12DAE, // ETH emission
      0xB69507BABa877B1859Be6Ff9e1922Ba7A2b1549e, // U/USDT LP incentives
      0xbF760451919d3162f18e73147D212FFeA6bda705, // Borrow emission
      0xC3e73f8e7010E5FBD083AB4C5b29476A3fdF5eC5, // bStock emission
      0xCb571b4ac0dB9c64B9ADdD2e6f3d1c7A84E5bfF4 // Lending emission LISTA and SOLV
    ];
  }

  function _loadTargets() internal {
    targets.push(Target("AsterRewards", ASTER_REWARDS, 0, true));
    targets.push(Target("AsterVault", ASTER_VAULT, 1, false));
    targets.push(Target("LisAsterStaking", LIS_ASTER_STAKING, 2, false));
    targets.push(Target("LisAsterDistributor", LIS_ASTER_DISTRIBUTOR, 3, true));
    targets.push(Target("LendingRewardsDistributor", LENDING_REWARDS_DISTRIBUTOR, 4, true));
    targets.push(Target("LendingRewardsDistributorV2", LENDING_REWARDS_DISTRIBUTOR_V2, 5, true));
    targets.push(Target("LendingRewardsDistributorV2 (Credit)", LENDING_REWARDS_DISTRIBUTOR_V2_CREDIT, 5, true));
    targets.push(
      Target("LendingRewardsDistributorV2 (Lista Rights)", LENDING_REWARDS_DISTRIBUTOR_V2_LISTA_RIGHTS, 5, true)
    );
    address[8] memory routers = _routers();
    for (uint256 i = 0; i < routers.length; i++) {
      targets.push(Target("RewardsRouter", routers[i], 6, true));
    }
    targets.push(Target("BpnEarnPool", BPN_EARN_POOL, 7, true));
    targets.push(Target("SurfinAdapter (BPN)", BPN_SURFIN_ADAPTER, 8, true));
    targets.push(Target("InterestDistributor (BPN)", BPN_INTEREST_DISTRIBUTOR, 9, true));
  }

  /// @dev zero-argument getters read before and after the upgrade, by implementation index
  function _getters(uint256 impl) internal pure returns (string memory) {
    if (impl == 0) {
      return "asterToken,distributor,feeRate,feeReceiver,getOperators,operator,operatorCount,paused,pendingAster";
    }
    if (impl == 1) return "asterToken,astherusVault,broker,lisAster,lisAsterManager,minDeposit,paused";
    if (impl == 2) return "lisAster,paused,totalSupply";
    if (impl == 3) {
      return
        "asterToken,lastSetTime,lisAster,merkleRoot,merkleRootUpdatedAt,paused,pendingMerkleRoot,pendingTotalAllocated,rewards,staking,totalAllocated,totalClaimed,totalNotified,vault,waitingPeriod";
    }
    if (impl == 4) return "lastSetTime,merkleRoot,paused,pendingMerkleRoot,token,waitingPeriod";
    if (impl == 5) return "lastSetTime,merkleRoot,paused,pendingMerkleRoot,waitingPeriod";
    if (impl == 6) return "paused";
    if (impl == 7) {
      return
        "adapter,asset,cap,confirmedBatchId,currentBatchId,dailyLimit,decimals,depositPaused,getWhitelist,lastDay,minDeposit,minWithdraw,name,nextRequestId,paused,symbol,totalConfirmedUnclaimed,totalEscrowed,totalPendingWithdraw,totalPrincipal,totalSupply,whitelistEnabled,withdrawQuota";
    }
    if (impl == 8) {
      return
        "accruedFee,asset,deployedToSurfin,feeReceiver,flexPool,floorRate,freeIdle,hardFloor,idleBalance,instantWithdrawable,interestDistributor,lockedPool,maxDeployToSurfin,onDemandUnfunded,paused,surfinWallet,unfundedWithdrawals";
    }
    return "lastSetTime,merkleRoot,paused,pendingActivationTime,pendingMerkleRoot,token,totalClaimed,waitingPeriod";
  }

  function run() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");

    uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    console.log("Chain ID:        ", block.chainid);
    console.log("Deployer:        ", vm.addr(pk));

    vm.startBroadcast(pk);
    address[] memory impls = _deploy();
    vm.stopBroadcast();

    _logHandOff(impls);
    console.log("Next: replay([impl0,...,impl9]), then schedule the upgrades");
  }

  /// @notice fork-only: upgrade every proxy as its DEFAULT_ADMIN with implementations that are
  ///         already deployed, and compare the state of every proxy before and after.
  function replay(address[] calldata impls) public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    require(impls.length == IMPL_COUNT, "expect 10 implementations");
    for (uint256 i = 0; i < impls.length; i++) {
      require(impls[i].code.length > 0, "implementation not deployed");
    }
    _replayUpgrades(impls);
    _logHandOff(impls);
  }

  /// @notice fork-only: deploy the implementations on the fork and run the same check.
  function dryRun() public {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    _replayUpgrades(_deploy());
  }

  function _deploy() internal returns (address[] memory impls) {
    impls = new address[](IMPL_COUNT);
    impls[0] = address(new AsterRewards());
    impls[1] = address(new AsterVault());
    impls[2] = address(new LisAsterStaking());
    impls[3] = address(new LisAsterDistributor());
    impls[4] = address(new LendingRewardsDistributor());
    impls[5] = address(new LendingRewardsDistributorV2());
    impls[6] = address(new RewardsRouter());
    impls[7] = address(new BpnEarnPool());
    // the asset is an immutable of the adapter: take it from the live proxy
    impls[8] = address(new SurfinAdapter(SurfinAdapter(BPN_SURFIN_ADAPTER).asset()));
    impls[9] = address(new InterestDistributor());
  }

  function _logHandOff(address[] memory impls) internal {
    if (targets.length == 0) _loadTargets();
    console.log("----------------------------------------------------");
    for (uint256 i = 0; i < targets.length; i++) {
      Target memory t = targets[i];
      console.log(t.name);
      console.log("  proxy:   ", t.proxy);
      console.log("  NEW impl:", impls[t.impl]);
      console.log("  admin:   ", _admin(t));
      console.log(
        t.hasBot
          ? "  call:     upgradeToAndCall(impl, setBotRoleAdmin calldata)"
          : "  call:     upgradeToAndCall(impl, 0x)"
      );
    }
    console.log("setBotRoleAdmin calldata:");
    console.logBytes(abi.encodeWithSignature("setBotRoleAdmin()"));
  }

  function _replayUpgrades(address[] memory impls) internal {
    if (targets.length == 0) _loadTargets();

    require(
      SurfinAdapter(impls[8]).asset() == SurfinAdapter(BPN_SURFIN_ADAPTER).asset(),
      "SurfinAdapter: asset of the implementation differs from the proxy"
    );

    bytes memory setBotRoleAdmin = abi.encodeWithSignature("setBotRoleAdmin()");

    for (uint256 i = 0; i < targets.length; i++) {
      Target memory t = targets[i];
      IUpgradeable proxy = IUpgradeable(t.proxy);
      address admin = _admin(t);

      bytes32 stateBefore = _state(t);

      vm.prank(admin);
      proxy.upgradeToAndCall(impls[t.impl], t.hasBot ? setBotRoleAdmin : bytes(""));

      require(_impl(t.proxy) == impls[t.impl], string.concat(t.name, ": implementation not set"));
      require(_state(t) == stateBefore, string.concat(t.name, ": state changed by the upgrade"));
      require(proxy.hasRole(DEFAULT_ADMIN_ROLE, admin), string.concat(t.name, ": admin lost DEFAULT_ADMIN"));
      if (t.hasBot) {
        require(proxy.getRoleAdmin(BOT) == MANAGER, string.concat(t.name, ": BOT admin is not MANAGER"));
      }
    }

    console.log("Upgrade replay on the fork: OK (proxies checked:", targets.length, ")");
  }

  function _impl(address proxy) internal view returns (address) {
    return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
  }

  /// @dev the DEFAULT_ADMIN that upgrades the proxy: its first listed member
  function _admin(Target memory t) internal view returns (address) {
    IUpgradeable proxy = IUpgradeable(t.proxy);
    require(proxy.getRoleMemberCount(DEFAULT_ADMIN_ROLE) > 0, string.concat(t.name, ": no DEFAULT_ADMIN"));
    return proxy.getRoleMember(DEFAULT_ADMIN_ROLE, 0);
  }

  /// @dev hash of every getter of the proxy and of the member count of each role
  function _state(Target memory t) internal view returns (bytes32 h) {
    string[] memory getters = vm.split(_getters(t.impl), ",");
    for (uint256 i = 0; i < getters.length; i++) {
      (bool ok, bytes memory ret) = t.proxy.staticcall(abi.encodeWithSignature(string.concat(getters[i], "()")));
      require(ok, string.concat(t.name, ": getter reverts: ", getters[i]));
      h = keccak256(abi.encode(h, ret));
    }
    IUpgradeable proxy = IUpgradeable(t.proxy);
    h = keccak256(
      abi.encode(
        h,
        proxy.getRoleMemberCount(DEFAULT_ADMIN_ROLE),
        proxy.getRoleMemberCount(MANAGER),
        proxy.getRoleMemberCount(BOT),
        proxy.getRoleMemberCount(PAUSER)
      )
    );
  }
}
