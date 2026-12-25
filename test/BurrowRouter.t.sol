// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BurrowRouter} from "../src/BurrowRouter.sol";

/// Runs against a Base mainnet fork: BASE_RPC_URL=https://mainnet.base.org forge test
contract BurrowRouterForkTest is Test {
    address constant ANTS = 0xa87EE81b2C0Bc659307ca2D9ffdC38514DD85263;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SWAP_ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;

    address owner = makeAddr("owner");
    address staker = makeAddr("staker");
    address ops = makeAddr("ops");
    address keeper = makeAddr("keeper");
    address sink = makeAddr("creditSink");
    BurrowRouter r;

    bytes wethPath = abi.encodePacked(WETH, uint24(500), USDC, uint24(10_000), ANTS);
    bytes usdcPath = abi.encodePacked(USDC, uint24(10_000), ANTS);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("base"));
        r = new BurrowRouter(_config());
    }

    function _config() private view returns (BurrowRouter.Config memory c) {
        c = BurrowRouter.Config(ANTS, USDC, WETH, SWAP_ROUTER, staker, ops, 1_000, sink, 3_000, owner, keeper, new bytes[](3));
        (c.paths[0], c.paths[1], c.paths[2]) = (wethPath, wethToUsdc, usdcPath);
    }

    /// Fees come in as ETH, one eat turns them into every leg.
    function test_ethFeesReachEveryLeg() public {
        (bool ok,) = address(r).call{value: 0.05 ether}("");
        assertTrue(ok, "takes ETH");

        vm.prank(keeper);
        (uint256 ants, uint256 usdc) = r.eatSplit(wethPath, wethToUsdc, 0, 0.0135 ether, 1, 1);
        assertEq(IERC20(ANTS).balanceOf(staker), ants);
        assertEq(IERC20(USDC).balanceOf(sink), usdc);
        assertEq(IERC20(WETH).balanceOf(ops), 0.005 ether, "ops cut is paid in WETH");
        assertEq(address(r).balance + IERC20(WETH).balanceOf(address(r)), 0, "nothing left behind");
    }

    function test_eatsEthAndWethTogether() public {
        vm.deal(address(r), 0.02 ether);
        deal(WETH, address(r), 0.03 ether);
        vm.prank(keeper);
        r.eat(wethPath, 0, 1);
        assertEq(IERC20(WETH).balanceOf(ops), 0.005 ether, "10% of both");
        assertEq(address(r).balance + IERC20(WETH).balanceOf(address(r)), 0);
    }

    function test_onlyApprovedPaths() public {
        bytes memory other = abi.encodePacked(USDC, uint24(3_000), ANTS);
        bytes memory detour = abi.encodePacked(USDC, uint24(500), makeAddr("own token"), uint24(500), ANTS);
        deal(USDC, address(r), 100e6);
        vm.startPrank(keeper);
        vm.expectRevert(BurrowRouter.PathNotApproved.selector);
        r.eat(other, 0, 1);
        vm.expectRevert(BurrowRouter.PathNotApproved.selector);
        r.eat(detour, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        r.setPath(other, true);
        vm.stopPrank();

        vm.prank(owner);
        r.setPath(usdcPath, false);
        vm.prank(keeper);
        vm.expectRevert(BurrowRouter.PathNotApproved.selector);
        r.eat(usdcPath, 0, 1);

        vm.prank(owner);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.setPath(abi.encodePacked(USDC, uint24(500), WETH), true); // ends in neither ANTS nor USDC
    }

    function test_creditPathNeedsApprovalToo() public {
        vm.prank(owner);
        r.setPath(wethToUsdc, false);
        vm.deal(address(r), 1 ether);
        vm.prank(keeper);
        vm.expectRevert(BurrowRouter.PathNotApproved.selector);
        r.eatSplit(wethPath, wethToUsdc, 0, 0.1 ether, 1, 1);
    }

    function test_everySwapNeedsAFloor() public {
        vm.deal(address(r), 1 ether);
        vm.startPrank(keeper);
        vm.expectRevert(BurrowRouter.NoFloor.selector);
        r.eat(wethPath, 0, 0);
        vm.expectRevert(BurrowRouter.NoFloor.selector);
        r.eatSplit(wethPath, wethToUsdc, 0, 0.1 ether, 1, 0);
        vm.stopPrank();
    }

    function test_ownershipMovesInTwoSteps() public {
        address next = makeAddr("next");
        vm.prank(owner);
        r.transferOwnership(next);
        assertEq(r.owner(), owner);
        vm.prank(next);
        r.acceptOwnership();
        assertEq(r.owner(), next);
        vm.prank(next);
        vm.expectRevert(BurrowRouter.RenounceDisabled.selector);
        r.renounceOwnership();
    }

    function test_eatsWethIntoAntsForStaker() public {
        deal(WETH, address(r), 1 ether);
        vm.prank(keeper);
        uint256 out = r.eat(wethPath, 0, 1);
        assertGt(out, 0);
        assertEq(IERC20(ANTS).balanceOf(staker), out);
        assertEq(IERC20(WETH).balanceOf(ops), 0.1 ether, "10% ops cut");
        assertEq(IERC20(WETH).balanceOf(address(r)), 0, "nothing left behind");
        assertEq(r.totalAntsEaten(), out);
    }

    function test_eatsUsdcPartialAmount() public {
        deal(USDC, address(r), 1_000e6);
        vm.prank(keeper);
        uint256 out = r.eat(usdcPath, 400e6, 1);
        assertGt(out, 0);
        assertEq(IERC20(ANTS).balanceOf(staker), out);
        assertEq(IERC20(USDC).balanceOf(ops), 40e6);
        assertEq(IERC20(USDC).balanceOf(address(r)), 600e6);
    }

    bytes wethToUsdc = abi.encodePacked(WETH, uint24(500), USDC);

    function test_splitSendsCreditLegAsUsdcToSink() public {
        deal(WETH, address(r), 1 ether);
        vm.prank(keeper);
        (uint256 ants, uint256 usdc) = r.eatSplit(wethPath, wethToUsdc, 0, 0.27 ether, 1, 1);
        assertGt(ants, 0);
        assertGt(usdc, 0);
        assertEq(IERC20(USDC).balanceOf(sink), usdc, "credit leg lands at the sink");
        assertEq(IERC20(ANTS).balanceOf(staker), ants);
        assertEq(IERC20(WETH).balanceOf(ops), 0.1 ether);
        assertEq(IERC20(WETH).balanceOf(address(r)), 0, "nothing left behind");
        assertEq(r.totalCreditUsdc(), usdc);
    }

    function test_splitUsdcGoesStraightToSink() public {
        deal(USDC, address(r), 1_000e6);
        vm.prank(keeper);
        (, uint256 usdc) = r.eatSplit(usdcPath, "", 0, 270e6, 1, 270e6);
        assertEq(usdc, 270e6);
        assertEq(IERC20(USDC).balanceOf(sink), 270e6);
        assertEq(IERC20(USDC).balanceOf(ops), 100e6);
    }

    function test_creditLegCannotPassCeiling() public {
        deal(USDC, address(r), 1_000e6);
        vm.prank(keeper);
        vm.expectRevert(BurrowRouter.CreditTooLarge.selector);
        r.eatSplit(usdcPath, "", 0, 270e6 + 1, 1, 0); // 30% of the 900 left after ops
    }

    function test_creditPathMustEndInUsdcFromSameToken() public {
        deal(WETH, address(r), 1 ether);
        vm.prank(keeper);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.eatSplit(wethPath, wethPath, 0, 0.1 ether, 1, 0); // ends in ANTS, not USDC
        vm.prank(keeper);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.eatSplit(wethPath, abi.encodePacked(ANTS, uint24(10_000), USDC), 0, 0.1 ether, 1, 0);
    }

    function test_slippageFloorReverts() public {
        deal(USDC, address(r), 100e6);
        vm.prank(keeper);
        vm.expectRevert();
        r.eat(usdcPath, 0, 1_000_000e18);
    }

    function test_onlyKeeperOrOwnerEats() public {
        deal(USDC, address(r), 100e6);
        vm.prank(makeAddr("rando"));
        vm.expectRevert(BurrowRouter.NotKeeper.selector);
        r.eat(usdcPath, 0, 1);
    }

    function test_pathMustEndInAnts() public {
        deal(USDC, address(r), 100e6);
        vm.startPrank(keeper);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.eat(abi.encodePacked(USDC, uint24(500), WETH), 0, 1);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.eat(abi.encodePacked(ANTS, uint24(10_000), USDC, uint24(10_000), ANTS), 0, 1);
        vm.expectRevert(BurrowRouter.BadPath.selector);
        r.eat(hex"1234", 0, 1);
        vm.stopPrank();
    }

    function test_forwardSendsAllAntsToStakerNoCut() public {
        deal(ANTS, address(r), 500e18);
        vm.prank(makeAddr("anyone"));
        r.forward();
        assertEq(IERC20(ANTS).balanceOf(staker), 500e18);
        assertEq(IERC20(ANTS).balanceOf(ops), 0);
    }

    function test_ownerRotatesKeeper() public {
        address k2 = makeAddr("k2");
        vm.prank(owner);
        r.setKeeper(k2);
        assertEq(r.keeper(), k2);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        r.setKeeper(keeper);
    }

    function test_constructorCapsOpsCut() public {
        BurrowRouter.Config memory c = _config();
        c.opsBps = 2_001;
        vm.expectRevert(bytes("ops cut > 20%"));
        new BurrowRouter(c);
    }

    function test_constructorCapsCreditLeg() public {
        BurrowRouter.Config memory c = _config();
        c.creditMaxBps = 3_001;
        vm.expectRevert(bytes("credit leg > 30%"));
        new BurrowRouter(c);
    }
}
