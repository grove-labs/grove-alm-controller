// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.21;

import { ALMProxy }          from "../../../src/ALMProxy.sol";
import { ForeignController } from "../../../src/ForeignController.sol";
import { MainnetController } from "../../../src/MainnetController.sol";
import { RateLimits }        from "../../../src/RateLimits.sol";
import { RateLimitHelpers }  from "../../../src/RateLimitHelpers.sol";
import { UniswapV3Lib }      from "../../../src/libraries/UniswapV3Lib.sol";

import { ISwapRouter } from "../../../src/interfaces/UniswapV3Interfaces.sol";

import { MockDaiUsds } from "../mocks/MockDaiUsds.sol";
import { MockPSM }     from "../mocks/MockPSM.sol";
import { MockVault }   from "../mocks/MockVault.sol";

import { MockDecimalsToken, MockUniswapV3Pool, MockUniswapV3SwapRouter } from "../mocks/MockUniswapV3.sol";

import "../UnitTestBase.t.sol";

interface IUniswapV3SwapControllerLike {
    function grantRole(bytes32 role, address account) external;
    function setMaxSlippage(address pool, uint256 maxSlippage) external;
    function setUniswapV3PoolMaxTickDelta(address pool, uint24 maxTickDelta) external;
    function setUniswapV3TwapSecondsAgo(address pool, uint32 twapSecondsAgo) external;
    function setUniswapV3SwapMaxSlippage(address pool, uint64 swapMaxSlippage) external;
    function swapUniswapV3(
        address pool,
        address tokenIn,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24  swapMaxTickDelta
    ) external returns (uint256 amountOut);
}

abstract contract UniswapV3SwapAnchorTestBase is UnitTestBase {

    uint64 internal constant SWAP_MAX_SLIPPAGE = 0.999e18;

    ALMProxy                     internal almProxy;
    RateLimits                   internal rateLimits;
    MockUniswapV3SwapRouter      internal router;
    IUniswapV3SwapControllerLike internal controller;

    function setUp() public {
        almProxy   = new ALMProxy(admin);
        rateLimits = new RateLimits(admin);
        router     = new MockUniswapV3SwapRouter();
        controller = IUniswapV3SwapControllerLike(
            _deployController(address(almProxy), address(rateLimits), address(router))
        );

        vm.startPrank(admin);
        almProxy.grantRole(CONTROLLER, address(controller));
        rateLimits.grantRole(CONTROLLER, address(controller));
        controller.grantRole(RELAYER, relayer);
        vm.stopPrank();
    }

    function _deployController(address proxy, address rateLimits_, address router_) internal virtual returns (address);

    function _setUpPool(uint8 decimalsIn, uint8 decimalsOut)
        internal
        returns (address pool, MockDecimalsToken tokenIn, MockDecimalsToken tokenOut)
    {
        tokenIn  = new MockDecimalsToken(decimalsIn);
        tokenOut = new MockDecimalsToken(decimalsOut);

        pool = address(new MockUniswapV3Pool(address(tokenIn), address(tokenOut)));

        vm.startPrank(admin);
        controller.setUniswapV3SwapMaxSlippage(pool, SWAP_MAX_SLIPPAGE);
        controller.setUniswapV3PoolMaxTickDelta(pool, 200);
        controller.setUniswapV3TwapSecondsAgo(pool, 600);
        rateLimits.setUnlimitedRateLimitData(
            RateLimitHelpers.makeAssetDestinationKey(UniswapV3Lib.LIMIT_UNISWAP_V3_SWAP, address(tokenIn), pool)
        );
        vm.stopPrank();
    }

    function _swap(
        address           pool,
        MockDecimalsToken tokenIn,
        uint256           amountIn,
        uint256           minAmountOut,
        uint256           amountSpent,
        uint256           amountOut
    )
        internal
        returns (uint256)
    {
        tokenIn.mint(address(almProxy), amountIn);
        router.setResult(amountSpent, amountOut);

        vm.prank(relayer);
        return controller.swapUniswapV3(pool, address(tokenIn), amountIn, minAmountOut, 200);
    }

    function _expectSwapRevert(
        address           pool,
        MockDecimalsToken tokenIn,
        uint256           amountIn,
        uint256           amountSpent,
        uint256           amountOut,
        bytes memory      reason
    )
        internal
    {
        tokenIn.mint(address(almProxy), amountIn);
        router.setResult(amountSpent, amountOut);

        vm.prank(relayer);
        vm.expectRevert(reason);
        controller.swapUniswapV3(pool, address(tokenIn), amountIn, 1, 200);
    }

    function test_swap_revertsWhenSwapMaxSlippageNotSet() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        vm.startPrank(admin);
        controller.setUniswapV3SwapMaxSlippage(pool, 0);
        controller.setMaxSlippage(pool, 0.999e18);
        vm.stopPrank();

        tokenIn.mint(address(almProxy), 1_000e6);
        router.setResult(1_000e6, 1_000e6);

        vm.expectCall(address(router), abi.encodeWithSelector(ISwapRouter.exactInputSingle.selector), 0);

        vm.prank(relayer);
        vm.expectRevert("UniswapV3Lib/swap-max-slippage-not-set");
        controller.swapUniswapV3(pool, address(tokenIn), 1_000e6, 999e6, 200);
    }

    function test_swap_passesWithOnlySwapMaxSlippageSet() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        uint256 amountOut = _swap(pool, tokenIn, 1_000e6, 999e6, 1_000e6, 999e6);

        assertEq(amountOut, 999e6);
    }

    function test_swap_maxSlippageDoesNotMoveSwapBound() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        vm.prank(admin);
        controller.setMaxSlippage(pool, 0.5e18);

        _expectSwapRevert(pool, tokenIn, 1_000e6, 1_000e6, 999e6 - 1, "UniswapV3Lib/min-amount-out-too-low");

        vm.prank(admin);
        controller.setMaxSlippage(pool, 1e18);

        assertEq(_swap(pool, tokenIn, 1_000e6, 1, 1_000e6, 999e6), 999e6);
    }

    function test_swap_swapMaxSlippageMovesSwapBound() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        _expectSwapRevert(pool, tokenIn, 1_000e6, 1_000e6, 990e6, "UniswapV3Lib/min-amount-out-too-low");

        vm.prank(admin);
        controller.setUniswapV3SwapMaxSlippage(pool, 0.99e18);

        assertEq(_swap(pool, tokenIn, 1_000e6, 1, 1_000e6, 990e6), 990e6);

        _expectSwapRevert(pool, tokenIn, 1_000e6, 1_000e6, 990e6 - 1, "UniswapV3Lib/min-amount-out-too-low");
    }

    function test_swap_passesWhenAmountOutEqualsThreshold() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        uint256 amountOut = _swap(pool, tokenIn, 999_839_358_929, 1, 999_839_358_929, 998_839_519_570);

        assertEq(amountOut, 998_839_519_570);
    }

    function test_swap_revertsWhenAmountOutOneUnitBelowThreshold() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        _expectSwapRevert(
            pool, tokenIn, 999_839_358_929, 999_839_358_929, 998_839_519_569, "UniswapV3Lib/min-amount-out-too-low"
        );
    }

    function test_swap_passesWithFlooredMinAmountOut() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        uint256 amountIn     = 2_679_069_457_684;
        uint256 minAmountOut = 2_676_390_388_226;

        assertEq(minAmountOut, amountIn * 999 / 1000);
        assertLt(minAmountOut * 1e18, amountIn * SWAP_MAX_SLIPPAGE);

        uint256 amountOut = _swap(pool, tokenIn, amountIn, minAmountOut, amountIn, minAmountOut);

        assertEq(amountOut, minAmountOut);
    }

    function testFuzz_swap_passesWithFlooredMinAmountOut(uint256 amountIn) public {
        amountIn = bound(amountIn, 1_000, 100_000_000e6);

        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        uint256 minAmountOut = amountIn * 999 / 1000;

        _swap(pool, tokenIn, amountIn, minAmountOut, amountIn, minAmountOut);
    }

    function test_swap_mixedDecimals_18to6_threshold() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(18, 6);

        uint256 amountIn = 1_234_567_891_234_567_891_234;

        _expectSwapRevert(pool, tokenIn, amountIn, amountIn, 1_233_333_322, "UniswapV3Lib/min-amount-out-too-low");

        uint256 amountOut = _swap(pool, tokenIn, amountIn, 1, amountIn, 1_233_333_323);

        assertEq(amountOut, 1_233_333_323);
    }

    function test_swap_mixedDecimals_6to18_threshold() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 18);

        uint256 amountIn = 1_234_567_891;

        _expectSwapRevert(
            pool, tokenIn, amountIn, amountIn, 1_233_333_323_108_999_999_999, "UniswapV3Lib/min-amount-out-too-low"
        );

        uint256 amountOut = _swap(pool, tokenIn, amountIn, 1, amountIn, 1_233_333_323_109_000_000_000);

        assertEq(amountOut, 1_233_333_323_109_000_000_000);
    }

    function test_swap_partialFill_usesAmountSpent() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        uint256 amountIn    = 1_000_000e6;
        uint256 amountSpent = 400_000e6;

        bytes32 key = RateLimitHelpers.makeAssetDestinationKey(
            UniswapV3Lib.LIMIT_UNISWAP_V3_SWAP,
            address(tokenIn),
            pool
        );

        vm.prank(admin);
        rateLimits.setRateLimitData(key, 2_000_000e6, 0);

        uint256 amountOut = _swap(pool, tokenIn, amountIn, 1, amountSpent, 399_600e6);

        assertEq(amountOut, 399_600e6);
        assertLt(amountOut, amountIn * 999 / 1000);
        assertEq(tokenIn.balanceOf(address(almProxy)), amountIn - amountSpent);
        assertEq(rateLimits.getCurrentRateLimit(key), 2_000_000e6 - amountSpent);
    }

    function test_swap_partialFill_revertsOneUnitBelowThreshold() public {
        ( address pool, MockDecimalsToken tokenIn, ) = _setUpPool(6, 6);

        _expectSwapRevert(pool, tokenIn, 1_000_000e6, 400_000e6, 399_600e6 - 1, "UniswapV3Lib/min-amount-out-too-low");
    }

}

contract MainnetControllerUniswapV3SwapAnchorTests is UniswapV3SwapAnchorTestBase {

    function _deployController(address proxy, address rateLimits_, address router_)
        internal override returns (address)
    {
        return address(new MainnetController(
            admin,
            proxy,
            rateLimits_,
            address(new MockVault(makeAddr("buffer"))),
            address(new MockPSM(makeAddr("usdc"))),
            address(new MockDaiUsds(makeAddr("dai"))),
            makeAddr("cctp"),
            router_,
            makeAddr("uniswapV3PositionManager")
        ));
    }

}

contract ForeignControllerUniswapV3SwapAnchorTests is UniswapV3SwapAnchorTestBase {

    function _deployController(address proxy, address rateLimits_, address router_)
        internal override returns (address)
    {
        return address(new ForeignController(
            admin,
            proxy,
            rateLimits_,
            makeAddr("psm"),
            makeAddr("usdc"),
            makeAddr("cctp"),
            makeAddr("pendleRouter"),
            router_,
            makeAddr("uniswapV3PositionManager"),
            makeAddr("midnight")
        ));
    }

}
