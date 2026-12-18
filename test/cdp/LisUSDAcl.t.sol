pragma solidity ^0.8.10;

import "forge-std/Test.sol";

import "../../src/cdp/LisUSD.sol";

// The mainnet ProxyAdmin is OpenZeppelin v4; only what the test calls is declared here.
interface IProxyAdminV4 {
  function owner() external view returns (address);

  function upgrade(address proxy, address implementation) external;
}

contract LisUSDAclTest is Test {
    address user0 = address(0x0A11AA);
    address user1 = address(0x1A11AA);

    address newAdmin0 = address(0x2A11AA);
    address newAdmin1 = address(0x3A11AA);

    address manager0 = address(0x4A11AA);
    address manager1 = address(0x5A11AA);

    // stands in for a CDP module holding the MINTER role; HayJoin lost it when the CDP was sunset
    address minter = address(0x6A11AA);

    // HayJoin, no longer a minter: used below as an account with no role
    address constant HAY_JOIN = 0x4C798F81de7736620Cd8e6510158b1fE758e22F7;

    LisUSD lisUSD;

    function setUp() public {
        vm.createSelectFork("https://bsc-dataseed.binance.org");

        IProxyAdminV4 proxyAdmin = IProxyAdminV4(address(0x1Fa3E4718168077975fF4039304CC2e19Ae58c4C));
        vm.startPrank(address(proxyAdmin.owner()));
        LisUSD newLisUSD = new LisUSD();
        address proxy = address(0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5);
        proxyAdmin.upgrade(proxy, address(newLisUSD));
        vm.stopPrank();

        lisUSD = LisUSD(0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5);

        vm.prank(lisUSD.DEFAULT_ADMIN());
        lisUSD.rely(minter, 1);
    }

    function test_setUp() public {
        deal(address(lisUSD), user0, 0);

        vm.startPrank(minter);
        lisUSD.mint(user0, 100 ether);
        vm.stopPrank();

        assertEq(100 ether, lisUSD.balanceOf(user0));

        vm.startPrank(HAY_JOIN);
        vm.expectRevert("LisUSD/not-authorized-minter");
        lisUSD.mint(user0, 100 ether);
        vm.stopPrank();
    }

    function test_rely_minter() public {
        vm.startPrank(lisUSD.DEFAULT_ADMIN());
        lisUSD.rely(newAdmin0, 1);
        vm.stopPrank();

        assertEq(1, lisUSD.wards(newAdmin0));

        vm.startPrank(newAdmin0);
        lisUSD.mint(user1, 100 ether);
        vm.stopPrank();
        assertEq(100 ether, lisUSD.balanceOf(user1));

        vm.startPrank(HAY_JOIN);
        vm.expectRevert("LisUSD/not-authorized-admin");
        lisUSD.rely(newAdmin1, 1);
        vm.stopPrank();
    }

    function test_deny_minter() public {
        test_rely_minter();

        vm.startPrank(HAY_JOIN);
        vm.expectRevert("LisUSD/not-authorized-admin");
        lisUSD.deny(newAdmin0);
        vm.stopPrank();
        assertEq(1, lisUSD.wards(newAdmin0));

        vm.startPrank(lisUSD.DEFAULT_ADMIN());
        lisUSD.deny(newAdmin0);
        vm.stopPrank();
        assertEq(0, lisUSD.wards(newAdmin0));

        // unable to mint
        vm.startPrank(newAdmin0);
        vm.expectRevert("LisUSD/not-authorized-minter");
        lisUSD.mint(user0, 100 ether);
        vm.stopPrank();
    }

    function test_rely_manager() public {
        vm.startPrank(manager0);
        vm.expectRevert("LisUSD/not-authorized-manager");
        lisUSD.setSupplyCap(80_000_000 ether);
        vm.stopPrank();

        vm.startPrank(lisUSD.DEFAULT_ADMIN());
        lisUSD.rely(manager0, 2);
        vm.stopPrank();

        // unable to mint
        vm.startPrank(manager0);
        vm.expectRevert("LisUSD/not-authorized-minter");
        lisUSD.mint(user0, 100 ether);
        vm.stopPrank();
    }

    function test_rely_admin() public {
        vm.startPrank(newAdmin1);
        vm.expectRevert("LisUSD/not-authorized-admin");
        lisUSD.rely(address(1), 3);
        vm.stopPrank();

        vm.startPrank(lisUSD.DEFAULT_ADMIN());
        lisUSD.rely(newAdmin1, 3);
        vm.stopPrank();
        assertEq(3, lisUSD.wards(newAdmin1));

        // unable to mint
        vm.startPrank(newAdmin1);
        vm.expectRevert("LisUSD/not-authorized-minter");
        lisUSD.mint(user0, 100 ether);
        vm.stopPrank();

        vm.startPrank(newAdmin1);
        lisUSD.rely(address(1), 3);
        vm.stopPrank();
        assertEq(3, lisUSD.wards(address(1)));

        vm.startPrank(address(1));
        lisUSD.rely(address(2), 3);
        vm.stopPrank();
        assertEq(3, lisUSD.wards(address(2)));
    }

    // ---------------------------------------------------------------- events, zero address, chain id, initializer

    event Rely(address indexed guy, uint256 role);
    event Deny(address indexed guy);

    function test_rely_deny_emitEvents() public {
        vm.startPrank(lisUSD.DEFAULT_ADMIN());

        vm.expectEmit(true, false, false, true, address(lisUSD));
        emit Rely(newAdmin0, 1);
        lisUSD.rely(newAdmin0, 1);

        vm.expectEmit(true, false, false, true, address(lisUSD));
        emit Deny(newAdmin0);
        lisUSD.deny(newAdmin0);

        vm.stopPrank();
    }

    function test_rely_deny_zeroAddress() public {
        vm.startPrank(lisUSD.DEFAULT_ADMIN());
        vm.expectRevert("LisUSD/zero-address");
        lisUSD.rely(address(0), 1);
        vm.expectRevert("LisUSD/zero-address");
        lisUSD.deny(address(0));
        vm.stopPrank();
    }

    function test_updateDomainSeparator_chainId() public {
        vm.prank(lisUSD.DEFAULT_ADMIN());
        lisUSD.rely(manager0, 2);

        bytes32 before = lisUSD.DOMAIN_SEPARATOR();
        vm.startPrank(manager0);
        vm.expectRevert("LisUSD/invalid-chain-id");
        lisUSD.updateDomainSeparator(1);
        assertEq(lisUSD.DOMAIN_SEPARATOR(), before, "separator unchanged");

        lisUSD.updateDomainSeparator(block.chainid);
        vm.stopPrank();
        assertEq(
            lisUSD.DOMAIN_SEPARATOR(),
            keccak256(
                abi.encode(
                    keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                    keccak256(bytes(lisUSD.name())),
                    keccak256(bytes(lisUSD.version())),
                    block.chainid,
                    address(lisUSD)
                )
            ),
            "separator bound to this chain"
        );
    }

    function test_implementation_cannotBeInitialized() public {
        LisUSD impl = new LisUSD();
        vm.expectRevert("Initializable: contract is already initialized");
        impl.initialize(block.chainid, "lisUSD", 1 ether);
    }
}
