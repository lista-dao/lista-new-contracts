pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "../../../src/cdp/psm/LisUSDPoolSet.sol";
// The repo-wide (v5) ERC1967Proxy, by path: test/cdp/ maps @openzeppelin to v4, and a second ERC1967Proxy
// artifact would make vm.getCode("ERC1967Proxy.sol") ambiguous for the suites that deploy through Upgrades.
import { ERC1967Proxy } from "lib/openzeppelin-contracts-upgradeable/lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "../../../src/cdp/psm/PSM.sol";
import "../../../src/cdp/psm/VaultManager.sol";
import "../../../src/cdp/LisUSD.sol";

// The mainnet ProxyAdmin is OpenZeppelin v4; only what the test calls is declared here.
interface IProxyAdminV4 {
  function owner() external view returns (address);

  function upgrade(address proxy, address implementation) external;
}

contract LisUSDPoolTest is Test {
  using stdStorage for StdStorage;

  LisUSDPoolSet lisUSDPool;
  address admin = address(0x1);
  address user1 = address(0x2);
  IProxyAdminV4 proxyAdmin = IProxyAdminV4(0xBd8789025E91AF10487455B692419F82523D29Be);
  address lisUSD = 0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5;
  address USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
  address USDT = 0x55d398326f99059fF775485246999027B3197955;

  address lisUSDAuth = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;

  uint256 MAX_UINT = 115792089237316195423570985008687907853269984665640564039457584007913129639935;
  uint256 MAX_DUTY = 1000000005781378656804590540;

  IProxyAdminV4 lisUSDProxyAdmin = IProxyAdminV4(0x1Fa3E4718168077975fF4039304CC2e19Ae58c4C);

  function setUp() public {
    vm.createSelectFork("bsc");

    vm.deal(admin, 100 ether);
    vm.deal(user1, 100 ether);

    vm.startPrank(admin);
    LisUSDPoolSet lisUSDPoolImpl = new LisUSDPoolSet();
    ERC1967Proxy lisUSDPoolProxy = new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, admin, admin, admin, admin, lisUSD, MAX_DUTY, 0)
    );

    lisUSDPool = LisUSDPoolSet(address(lisUSDPoolProxy));

    lisUSDPool.grantRole(lisUSDPool.BOT(), admin);
    lisUSDPool.setMaxAmount(1e18 * 1e9);
    lisUSDPool.setDuty(MAX_DUTY);
    lisUSDPool.registerPool(lisUSD, lisUSD, address(0));

    vm.stopPrank();

    vm.startPrank(lisUSDAuth);
    LisUSD lisUSDImpl = new LisUSD();
    lisUSDProxyAdmin.upgrade(lisUSD, address(lisUSDImpl));

    LisUSD(lisUSD).rely(address(lisUSDPool), 1);
    vm.stopPrank();
  }

  function test_depositAndWithdraw() public {
    deal(lisUSD, user1, 100 ether);
    deal(lisUSD, admin, 10000 ether);

    address[] memory pools = new address[](1);
    pools[0] = address(lisUSD);

    vm.startPrank(admin);
    lisUSDPool.setDuty(1000000005781378656804590540);
    IERC20(lisUSD).transfer(address(lisUSDPool), 100 ether);
    vm.stopPrank();

    vm.startPrank(user1);
    IERC20(lisUSD).approve(address(lisUSDPool), MAX_UINT);

    lisUSDPool.deposit(100 ether);

    uint256 lisUSDBalance = IERC20(lisUSD).balanceOf(user1);
    uint256 poolBalance = IERC20(lisUSD).balanceOf(address(lisUSDPool));
    uint256 userPoolEmissionWeights = lisUSDPool.poolEmissionWeights(lisUSD, user1);
    uint256 userTotalEmissionWeights = lisUSDPool.totalUserEmissionWeights(user1);

    skip(365 days);

    lisUSDBalance = IERC20(lisUSD).balanceOf(user1);
    poolBalance = IERC20(lisUSD).balanceOf(address(lisUSDPool));
    assertEq(lisUSDBalance, 0, "user1 lisUSD balance 1 error");
    assertEq(poolBalance, 200 ether, "pool lisUSD balance 1 error");
    assertEq(userPoolEmissionWeights, 100 ether, "user1 pool emission weights 1 error");
    assertEq(userTotalEmissionWeights, 100 ether, "user1 total emission weights 1 error");

    skip(365 days);

    uint256 lisUSDPoolBalance = lisUSDPool.assetBalanceOf(user1);
    assertEq(
      lisUSDPoolBalance,
      (100 ether * lisUSDPool.getRate()) / lisUSDPool.RATE_SCALE(),
      "user1 lisUSDPool balance 2 error"
    );
    lisUSDPool.withdraw(pools, lisUSDPoolBalance);
    lisUSDBalance = IERC20(lisUSD).balanceOf(user1);
    poolBalance = IERC20(lisUSD).balanceOf(address(lisUSDPool));
    userPoolEmissionWeights = lisUSDPool.poolEmissionWeights(lisUSD, user1);
    userTotalEmissionWeights = lisUSDPool.totalUserEmissionWeights(user1);
    assertEq(
      lisUSDBalance,
      (100 ether * lisUSDPool.getRate()) / lisUSDPool.RATE_SCALE(),
      "user1 lisUSD balance 2 error"
    );
    assertEq(
      poolBalance,
      200 ether - (100 ether * lisUSDPool.getRate()) / lisUSDPool.RATE_SCALE(),
      "pool lisUSD balance 2 error"
    );
    assertEq(userPoolEmissionWeights, 0, "user1 pool emission weights 2 error");
    assertEq(userTotalEmissionWeights, 0, "user1 total emission weights 2 error");

    vm.stopPrank();
  }

  function test_initialize() public {
    LisUSDPoolSet lisUSDPoolImpl = new LisUSDPoolSet();

    address zero = address(0x0);

    vm.expectRevert("admin cannot be zero address");
    new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, zero, admin, admin, admin, lisUSD, MAX_DUTY, 0)
    );

    vm.expectRevert("manager cannot be zero address");
    new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, admin, zero, admin, admin, lisUSD, MAX_DUTY, 0)
    );

    vm.expectRevert("pauser cannot be zero address");
    new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, admin, admin, zero, admin, lisUSD, MAX_DUTY, 0)
    );

    vm.expectRevert("bot cannot be zero address");
    new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, admin, admin, admin, zero, lisUSD, MAX_DUTY, 0)
    );

    vm.expectRevert("lisUSD cannot be zero address");
    new ERC1967Proxy(
      address(lisUSDPoolImpl),
      abi.encodeWithSelector(lisUSDPoolImpl.initialize.selector, admin, admin, admin, admin, zero, MAX_DUTY, 0)
    );

    assertEq(lisUSDPool.lisUSD(), lisUSD, "lisUSD error");
    assertEq(lisUSDPool.maxDuty(), MAX_DUTY, "maxDuty error");
  }

  function test_pause() public {
    vm.startPrank(user1);
    vm.expectRevert();
    lisUSDPool.pause();
    vm.stopPrank();

    vm.startPrank(admin);
    lisUSDPool.grantRole(lisUSDPool.PAUSER(), user1);
    vm.stopPrank();

    vm.startPrank(user1);
    lisUSDPool.pause();
    vm.stopPrank();

    assertTrue(lisUSDPool.paused(), "paused error");

    vm.startPrank(admin);
    lisUSDPool.unpause();
    vm.stopPrank();

    assertTrue(!lisUSDPool.paused(), "paused error");
  }

  function test_registerPool() public {
    deal(lisUSD, user1, 100 ether);
    address zero = address(0x0);

    vm.startPrank(user1);
    vm.expectRevert();
    lisUSDPool.registerPool(lisUSD, lisUSD, address(0));
    vm.stopPrank();

    vm.startPrank(admin);
    vm.expectRevert("pool cannot be zero address");
    lisUSDPool.registerPool(zero, lisUSD, address(0));
    vm.expectRevert("asset cannot be zero address");
    lisUSDPool.registerPool(lisUSD, zero, address(0));

    vm.expectRevert("pool already exists");
    lisUSDPool.registerPool(lisUSD, lisUSD, address(0));

    lisUSDPool.registerPool(USDT, USDT, address(0));

    (address asset, address distributor, bool active) = lisUSDPool.pools(USDT);
    assertTrue(active, "pool error");
    assertEq(asset, USDT, "asset error");
    assertEq(distributor, address(0), "distributor error");

    lisUSDPool.removePool(lisUSD);

    (asset, distributor, active) = lisUSDPool.pools(lisUSD);
    assertTrue(!active, "pool error");
    vm.stopPrank();

    vm.startPrank(user1);
    IERC20(lisUSD).approve(address(lisUSDPool), MAX_UINT);
    vm.expectRevert("pool not active");
    lisUSDPool.deposit(10 ether);
    vm.stopPrank();
  }

  function test_setMaxAmount() public {
    deal(lisUSD, user1, 100 ether);

    vm.startPrank(user1);
    vm.expectRevert();
    lisUSDPool.setMaxAmount(1e18 * 1e9);
    vm.stopPrank();

    vm.startPrank(admin);
    lisUSDPool.setMaxAmount(1e18);

    assertEq(lisUSDPool.maxAmount(), 1e18, "maxAmount error");
    vm.stopPrank();

    vm.startPrank(user1);
    IERC20(lisUSD).approve(address(lisUSDPool), MAX_UINT);
    vm.expectRevert("exceed max amount");
    lisUSDPool.deposit(10 ether);
    vm.stopPrank();
  }

  function test_withdrawAll() public {
    deal(lisUSD, user1, 1000 ether);
    deal(lisUSD, admin, 1000 ether);

    vm.startPrank(admin);
    lisUSDPool.setWithdrawDelay(5);
    IERC20(lisUSD).transfer(address(lisUSDPool), 1000 ether);
    vm.stopPrank();

    address[] memory pools = new address[](1);
    pools[0] = lisUSD;

    vm.startPrank(user1);
    IERC20(lisUSD).approve(address(lisUSDPool), MAX_UINT);
    lisUSDPool.deposit(100 ether);
    vm.expectRevert("withdraw delay not reached");
    lisUSDPool.withdraw(pools, 100 ether);

    skip(5);
    lisUSDPool.withdraw(pools, 100 ether);
    uint256 lisUSDBalance = IERC20(lisUSD).balanceOf(user1);
    assertEq(lisUSDBalance, 1000 ether, "user1 lisUSD balance 1 error");

    uint256 asset = lisUSDPool.assetBalanceOf(user1);
    lisUSDPool.withdrawAll(pools);
    lisUSDBalance = IERC20(lisUSD).balanceOf(user1);
    assertEq(lisUSDBalance - asset, 1000 ether, "user1 lisUSD balance 2 error");
    vm.stopPrank();
  }

  // ---------------------------------------------------------------- duty, maxDuty, withdrawDelay bounds and BOT role admin

  function _deposit(address user, uint256 amount) private {
    deal(lisUSD, user, amount);
    vm.startPrank(user);
    IERC20(lisUSD).approve(address(lisUSDPool), MAX_UINT);
    lisUSDPool.deposit(amount);
    vm.stopPrank();
  }

  function test_setDuty_bounds() public {
    uint256 scale = lisUSDPool.RATE_SCALE();
    vm.startPrank(admin);

    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(0);
    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(1);
    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(scale - 1);
    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(MAX_DUTY + 1);

    lisUSDPool.setDuty(scale);
    assertEq(lisUSDPool.duty(), scale, "duty at 0% APY");
    lisUSDPool.setDuty(MAX_DUTY);
    assertEq(lisUSDPool.duty(), MAX_DUTY, "duty at max");
    vm.stopPrank();
  }

  // a duty below RATE_SCALE is rejected after interest has accrued, and a duty of RATE_SCALE keeps the rate
  function test_setDuty_rateKeptAtZeroApy() public {
    _deposit(user1, 100 ether);
    skip(365 days);
    uint256 rateBefore = lisUSDPool.getRate();
    assertGt(rateBefore, lisUSDPool.RATE_SCALE(), "interest accrued");

    vm.startPrank(admin);
    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(1);
    vm.expectRevert("duty out of range");
    lisUSDPool.setDuty(0);

    // at 0% APY the rate stays where it is
    lisUSDPool.setDuty(lisUSDPool.RATE_SCALE());
    vm.stopPrank();
    assertEq(lisUSDPool.getRate(), rateBefore, "rate unchanged by setDuty");
    skip(365 days);
    assertEq(lisUSDPool.getRate(), rateBefore, "rate unchanged at 0% APY");
    assertEq(lisUSDPool.assetBalanceOf(user1), (100 ether * rateBefore) / lisUSDPool.RATE_SCALE(), "user assets follow the rate");
  }

  // with duty written to 0 directly in storage, getRate returns the stored rate
  function test_getRate_zeroDutyKeepsStoredRate() public {
    _deposit(user1, 100 ether);
    skip(365 days);
    uint256 scale = lisUSDPool.RATE_SCALE();
    vm.prank(admin);
    lisUSDPool.setDuty(scale); // settles rate
    uint256 stored = lisUSDPool.rate();
    assertGt(stored, scale, "stored rate above scale");

    stdstore.target(address(lisUSDPool)).sig("duty()").checked_write(uint256(0));
    assertEq(lisUSDPool.duty(), 0, "duty forced to zero");
    assertEq(lisUSDPool.getRate(), stored, "getRate equals stored rate");
  }

  function test_setDuty_whenPaused() public {
    vm.startPrank(admin);
    lisUSDPool.pause();
    vm.expectRevert("Pausable: paused");
    lisUSDPool.setDuty(MAX_DUTY);
    lisUSDPool.unpause();
    lisUSDPool.setDuty(MAX_DUTY);
    vm.stopPrank();
  }

  // raising the duty requires totalAssets() <= lisUSD balance; lowering does not
  function test_setDuty_underfunded() public {
    uint256 scale = lisUSDPool.RATE_SCALE();
    _deposit(user1, 100 ether);
    skip(365 days);
    assertGt(lisUSDPool.totalAssets(), IERC20(lisUSD).balanceOf(address(lisUSDPool)), "totalAssets above balance");

    vm.startPrank(admin);
    lisUSDPool.setDuty(scale); // lowering
    vm.expectRevert("pool underfunded");
    lisUSDPool.setDuty(scale + 1);
    vm.expectRevert("pool underfunded");
    lisUSDPool.setDuty(MAX_DUTY);
    vm.stopPrank();

    // after the difference is transferred in, the duty can be raised
    uint256 shortfall = lisUSDPool.totalAssets() - IERC20(lisUSD).balanceOf(address(lisUSDPool));
    deal(lisUSD, admin, shortfall);
    vm.startPrank(admin);
    IERC20(lisUSD).transfer(address(lisUSDPool), shortfall);
    lisUSDPool.setDuty(MAX_DUTY);
    vm.stopPrank();
    assertEq(lisUSDPool.duty(), MAX_DUTY, "duty raised");
  }

  function test_setMaxDuty_bounds() public {
    uint256 scale = lisUSDPool.RATE_SCALE();
    uint256 ceiling = lisUSDPool.MAX_DUTY_CEILING();
    vm.startPrank(admin);

    vm.expectRevert("maxDuty out of range");
    lisUSDPool.setMaxDuty(ceiling + 1);
    vm.expectRevert("maxDuty out of range");
    lisUSDPool.setMaxDuty(scale - 1);
    // duty is MAX_DUTY from setUp, and maxDuty has to stay >= duty
    vm.expectRevert("maxDuty out of range");
    lisUSDPool.setMaxDuty(MAX_DUTY - 1);

    lisUSDPool.setMaxDuty(ceiling);
    assertEq(lisUSDPool.maxDuty(), ceiling, "maxDuty at ceiling");

    lisUSDPool.setDuty(scale);
    lisUSDPool.setMaxDuty(scale);
    assertEq(lisUSDPool.maxDuty(), scale, "maxDuty at scale");
    vm.stopPrank();

    LisUSDPoolSet impl = new LisUSDPoolSet();
    vm.expectRevert("maxDuty out of range");
    new ERC1967Proxy(
      address(impl),
      abi.encodeWithSelector(impl.initialize.selector, admin, admin, admin, admin, lisUSD, ceiling + 1, 0)
    );
  }

  function test_setWithdrawDelay_cap() public {
    vm.startPrank(admin);
    lisUSDPool.setWithdrawDelay(7 days);
    assertEq(lisUSDPool.withdrawDelay(), 7 days, "delay at cap");
    vm.expectRevert("withdrawDelay too long");
    lisUSDPool.setWithdrawDelay(7 days + 1);
    vm.stopPrank();
  }

  // after setBotRoleAdmin, MANAGER can revoke BOT
  function test_setBotRoleAdmin() public {
    address manager = address(0x3);
    address bot = address(0x4);
    bytes32 BOT = lisUSDPool.BOT();
    bytes32 MANAGER = lisUSDPool.MANAGER();

    // initialize() already sets MANAGER as the BOT admin
    assertEq(lisUSDPool.getRoleAdmin(BOT), MANAGER, "BOT admin after initialize");

    // put the proxy back into the state of one initialized before that change
    stdstore.target(address(lisUSDPool)).sig("getRoleAdmin(bytes32)").with_key(BOT).checked_write(bytes32(0));
    assertEq(lisUSDPool.getRoleAdmin(BOT), bytes32(0), "BOT admin reset");

    vm.startPrank(admin);
    lisUSDPool.grantRole(MANAGER, manager);
    lisUSDPool.grantRole(BOT, bot);
    vm.stopPrank();

    vm.startPrank(manager);
    vm.expectRevert();
    lisUSDPool.revokeRole(BOT, bot);
    vm.expectRevert();
    lisUSDPool.setBotRoleAdmin();
    vm.stopPrank();

    vm.prank(admin);
    lisUSDPool.setBotRoleAdmin();
    assertEq(lisUSDPool.getRoleAdmin(BOT), MANAGER, "BOT admin is MANAGER");

    vm.prank(manager);
    lisUSDPool.revokeRole(BOT, bot);
    assertFalse(lisUSDPool.hasRole(BOT, bot), "bot revoked by manager");
  }
}
