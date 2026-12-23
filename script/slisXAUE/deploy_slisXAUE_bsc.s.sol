// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { SlisXAUE } from "../../src/slisXAUE/SlisXAUE.sol";
import { XAUTStaking } from "../../src/slisXAUE/XAUTStaking.sol";
import { XAUEAdapter } from "../../src/slisXAUE/XAUEAdapter.sol";
import { IXAUEOracle } from "../../src/slisXAUE/interface/IXAUEOracle.sol";

interface IXAUEFundTokenWiring {
  function asset() external view returns (address);
  function oracle() external view returns (address);
}

interface ITimelockDelay {
  function getMinDelay() external view returns (uint256);
}

interface ISafeThreshold {
  function getThreshold() external view returns (uint256);
}

/**
 * @title DeploySlisXAUEBsc
 * @notice BNB Chain deploy of SlisXAUE + XAUTStaking + XAUEAdapter: the same contracts as Ethereum, only
 *         the init parameters differ. The two chains are independent pools (own token, rate, cap, queue).
 *
 * @dev XAUE runs at the same addresses on both chains; the underlying is XAUt0 (symbol "XAUt", 6-dec).
 *
 *      Every production role is granted here: DEFAULT_ADMIN -> TimeLock, MANAGER -> Manager Safe,
 *      PAUSER -> PAUSER Safe + EmergencySwitchHub, BOT. The DEPLOYER also keeps admin & manager for the
 *      wiring and seeding, until deploy_slisXAUE_bsc_transferRole.s.sol removes them.
 *
 *      The Ethereum TimeLock address (0xa18ae7..) is an unrelated airdrop contract on BNB Chain, hence
 *      the custody probes in _preflight.
 *
 *      Post-deploy: (1) XAUE whitelists the adapter on the FundToken; (2) seed deposit, then BOT
 *      depositToVault; (3) remove the deployer roles; (4) Manager Safe registers the staking proxy on the hub.
 *
 * Usage:
 *   DEPLOYER_PRIVATE_KEY=<key> BSCSCAN_API_KEY=<key> \
 *     forge script script/slisXAUE/deploy_slisXAUE_bsc.s.sol:DeploySlisXAUEBsc \
 *     --rpc-url bsc --broadcast --verify -vvvv
 */
contract DeploySlisXAUEBsc is Script {
  struct Deployment {
    address slisXAUE;
    address staking;
    address adapter;
  }

  // --- External contracts ---
  address public constant XAUT = 0x21cAef8A43163Eea865baeE23b9C2E327696A3bf;
  address public constant XAUE_FUND_TOKEN = 0xd5D6840ed95F58FAf537865DcA15D5f99195F87a;
  address public constant XAUE_ORACLE = 0x0618BD112C396060d2b37B537b3d92e757644169;

  // --- Production role holders ---
  address public constant ADMIN = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253; // 24h TimeLock
  address public constant MANAGER_MULTISIG = 0x8d388136d578dCD791D081c6042284CED6d9B0c6; // Manager Safe
  address public constant BOT = 0x91fC4BA20685339781888eCA3E9E1c12d40F0e13;
  address public constant PAUSER = 0xEEfebb1546d88EA0909435DF6f615084DD3c5Bd8;
  address public constant EMERGENCY_SWITCH_HUB = 0x4455E7aE8b0F5cDdFEfeF5CEfDFC62F51A8801DF;
  address public constant FEE_RECEIVER = MANAGER_MULTISIG;

  // --- Initial parameters ---
  uint256 public constant MINT_CAP = 15_000 * 1e18; // MANAGER-tunable
  uint256 public constant FEE_RATE = 0.2e18; // 20% of NAV profit
  uint256 public constant MIN_DEPOSIT = 30_000; // 0.03 XAUt (6-dec)
  uint256 public constant MIN_WITHDRAW = 10_000; // 0.01 XAUt (6-dec)
  string public constant NAME = "Staked Lista XAUE";
  string public constant SYMBOL = "slisXAUE";

  function run() public {
    uint256 deployerPk = vm.envUint("DEPLOYER_PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);
    console.log("Deployer:", deployer);

    _preflight();

    vm.startBroadcast(deployerPk);
    Deployment memory d = _deploy(deployer);
    vm.stopBroadcast();

    _verify(d, deployer);

    console.log("SlisXAUE proxy:   ", d.slisXAUE);
    console.log("XAUTStaking proxy:", d.staking);
    console.log("XAUEAdapter proxy:", d.adapter);
    console.log("Next: 1) XAUE addToWhitelist(adapter); 2) seed deposit + BOT depositToVault;");
    console.log("      3) deploy_slisXAUE_bsc_transferRole.s.sol; 4) hub.addPausableContracts([staking])");
  }

  /// @dev Refuse to deploy against the wrong chain or a rewired XAUE. XAUTStaking.SCALE_RATIO hardcodes 6-dec.
  function _preflight() internal view {
    require(block.chainid == 56, "expect BSC mainnet (chainId 56)");
    require(IERC20Metadata(XAUT).decimals() == 6, "XAUt decimals != 6");
    require(IXAUEFundTokenWiring(XAUE_FUND_TOKEN).asset() == XAUT, "fund token asset mismatch");
    require(IXAUEFundTokenWiring(XAUE_FUND_TOKEN).oracle() == XAUE_ORACLE, "fund token oracle mismatch");
    require(IXAUEOracle(XAUE_ORACLE).getLatestPrice() > 0, "zero nav");
    require(ITimelockDelay(ADMIN).getMinDelay() == 1 days, "admin is not the 24h TimeLock");
    require(ISafeThreshold(MANAGER_MULTISIG).getThreshold() > 1, "manager is not a multisig");
  }

  /// @dev Every proxy is initialized atomically in its constructor; the staking <-> adapter and
  ///      slisXAUE <-> staking cycles are closed afterwards while the deployer holds admin + manager.
  function _deploy(address deployer) internal returns (Deployment memory d) {
    d.slisXAUE = address(
      new ERC1967Proxy(address(new SlisXAUE()), abi.encodeCall(SlisXAUE.initialize, (deployer, NAME, SYMBOL)))
    );
    d.adapter = address(
      new ERC1967Proxy(
        address(new XAUEAdapter(XAUT)),
        abi.encodeCall(
          XAUEAdapter.initialize,
          (deployer, deployer, BOT, d.slisXAUE, XAUE_FUND_TOKEN, XAUE_ORACLE, FEE_RECEIVER, FEE_RATE)
        )
      )
    );
    d.staking = address(
      new ERC1967Proxy(
        address(new XAUTStaking()),
        abi.encodeCall(XAUTStaking.initialize, (deployer, deployer, PAUSER, XAUT, d.slisXAUE, d.adapter, MINT_CAP))
      )
    );

    SlisXAUE slisXAUE = SlisXAUE(d.slisXAUE);
    XAUTStaking staking = XAUTStaking(d.staking);

    XAUEAdapter(d.adapter).setStaking(d.staking);
    slisXAUE.grantRole(slisXAUE.MINTER(), d.staking);
    staking.setMinDeposit(MIN_DEPOSIT);
    staking.setMinWithdraw(MIN_WITHDRAW);
    staking.grantRole(staking.PAUSER(), EMERGENCY_SWITCH_HUB);

    _grantCustody(d);
  }

  /// @dev SlisXAUE has no MANAGER.
  function _grantCustody(Deployment memory d) private {
    bytes32 admin = XAUTStaking(d.staking).DEFAULT_ADMIN_ROLE();
    bytes32 manager = XAUTStaking(d.staking).MANAGER();
    IAccessControl(d.slisXAUE).grantRole(admin, ADMIN);
    IAccessControl(d.staking).grantRole(admin, ADMIN);
    IAccessControl(d.staking).grantRole(manager, MANAGER_MULTISIG);
    IAccessControl(d.adapter).grantRole(admin, ADMIN);
    IAccessControl(d.adapter).grantRole(manager, MANAGER_MULTISIG);
  }

  function _verify(Deployment memory d, address deployer) internal view {
    SlisXAUE slisXAUE = SlisXAUE(d.slisXAUE);
    XAUTStaking staking = XAUTStaking(d.staking);
    XAUEAdapter adapter = XAUEAdapter(d.adapter);

    require(slisXAUE.hasRole(slisXAUE.MINTER(), d.staking), "minter not wired");
    require(slisXAUE.getRoleMemberCount(slisXAUE.MINTER()) == 1, "extra minter");
    require(slisXAUE.hasRole(slisXAUE.DEFAULT_ADMIN_ROLE(), deployer), "slisXAUE deployer admin");
    require(slisXAUE.hasRole(slisXAUE.DEFAULT_ADMIN_ROLE(), ADMIN), "slisXAUE admin");

    require(staking.asset() == XAUT, "staking asset");
    require(address(staking.slisXAUE()) == d.slisXAUE, "staking slisXAUE");
    require(staking.adapter() == d.adapter, "staking adapter");
    require(staking.mintCap() == MINT_CAP, "mintCap");
    require(staking.minDeposit() == MIN_DEPOSIT, "minDeposit");
    require(staking.minWithdraw() == MIN_WITHDRAW, "minWithdraw");
    require(staking.hasRole(staking.DEFAULT_ADMIN_ROLE(), ADMIN), "staking admin");
    require(staking.hasRole(staking.MANAGER(), MANAGER_MULTISIG), "staking manager");
    require(staking.hasRole(staking.PAUSER(), PAUSER), "pauser");
    require(staking.hasRole(staking.PAUSER(), EMERGENCY_SWITCH_HUB), "hub pauser");

    require(adapter.asset() == XAUT, "adapter asset");
    require(adapter.slisXAUE() == d.slisXAUE, "adapter slisXAUE");
    require(adapter.staking() == d.staking, "adapter staking");
    require(adapter.xaueFundToken() == XAUE_FUND_TOKEN, "adapter fund token");
    require(adapter.xaueOracle() == XAUE_ORACLE, "adapter oracle");
    require(adapter.feeReceiver() == FEE_RECEIVER, "feeReceiver");
    require(adapter.feeRate() == FEE_RATE, "feeRate");
    require(adapter.hasRole(adapter.DEFAULT_ADMIN_ROLE(), ADMIN), "adapter admin");
    require(adapter.hasRole(adapter.MANAGER(), MANAGER_MULTISIG), "adapter manager");
    require(adapter.hasRole(adapter.BOT(), BOT), "bot");
  }
}
