// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity >=0.8.0;

import "./UniswapV3.t.sol";

contract MainnetControllerUniswapV3SwapMaxSlippagePoC is UniswapV3ValueBoundTestBase {

    uint64  internal constant TIGHT = 0.999e18;
    uint256 internal constant LOOSE = 0.98e18;

    uint256 internal tokenId;
    uint128 internal liquidity;

    function setUp() public override {
        super.setUp();

        vm.prank(GROVE_PROXY);
        mainnetController.setUniswapV3SwapMaxSlippage(_getPool(), TIGHT);

        (tokenId, liquidity) = _mintProxyPosition();
    }

    function _mintProxyPosition() internal returns (uint256 tokenId_, uint128 liquidity_) {
        uint256 amount0 = _units(token0, 500_000);
        uint256 amount1 = _units(token1, 500_000);

        _fundProxy(amount0, amount1);

        vm.startPrank(address(almProxy));
        SafeERC20.forceApprove(IERC20OZ(address(token0)), UNISWAP_V3_POSITION_MANAGER, amount0);
        SafeERC20.forceApprove(IERC20OZ(address(token1)), UNISWAP_V3_POSITION_MANAGER, amount1);
        (tokenId_, liquidity_,,) = INonfungiblePositionManager(UNISWAP_V3_POSITION_MANAGER).mint(
            INonfungiblePositionManager.MintParams({
                token0         : address(token0),
                token1         : address(token1),
                fee            : poolFee,
                tickLower      : _toSpacedTick(initTick - 500),
                tickUpper      : _toSpacedTick(initTick + 500),
                amount0Desired : amount0,
                amount1Desired : amount1,
                amount0Min     : 0,
                amount1Min     : 0,
                recipient      : address(almProxy),
                deadline       : block.timestamp + 1 hours
            })
        );
        vm.stopPrank();
    }

    function _quoteRemove() internal returns (uint256 amount0, uint256 amount1) {
        uint256 snapshot = vm.snapshotState();

        vm.prank(address(almProxy));
        (amount0, amount1) = INonfungiblePositionManager(UNISWAP_V3_POSITION_MANAGER).decreaseLiquidity(
            INonfungiblePositionManager.DecreaseLiquidityParams({
                tokenId    : tokenId,
                liquidity  : liquidity,
                amount0Min : 0,
                amount1Min : 0,
                deadline   : block.timestamp + 1 hours
            })
        );

        vm.revertToState(snapshot);
    }

    function _nudgeSpotUp() internal {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        uint160 targetSqrtPriceX96 = sqrtPriceX96 + sqrtPriceX96 / 100_000;

        uint256 amountIn = _units(token1, 1_000_000_000);
        deal(address(token1), stranger, amountIn);

        vm.startPrank(stranger);
        SafeERC20.forceApprove(IERC20OZ(address(token1)), UNISWAP_V3_ROUTER, amountIn);
        ISwapRouter(UNISWAP_V3_ROUTER).exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn           : address(token1),
                tokenOut          : address(token0),
                fee               : poolFee,
                recipient         : stranger,
                amountIn          : amountIn,
                amountOutMinimum  : 0,
                sqrtPriceLimitX96 : targetSqrtPriceX96
            })
        );
        vm.stopPrank();

        (sqrtPriceX96,,,,,,) = pool.slot0();
        assertEq(sqrtPriceX96, targetSqrtPriceX96);
    }

    function _removeLiquidity(UniswapV3Lib.TokenAmounts memory min) internal returns (uint256, uint256) {
        vm.prank(relayer);
        return mainnetController.removeLiquidityUniswapV3(_getPool(), tokenId, liquidity, min, block.timestamp + 1 hours);
    }

    function _threshold(uint256 amountIn, uint256 slippage) internal pure returns (uint256) {
        return FullMath.mulDiv(amountIn, slippage, 1e18);
    }

    function test_poc_removeLiquidityNeedsLooseMaxSlippage() public {
        assertEq(mainnetController.maxSlippages(_getPool()), TIGHT);

        (uint256 quote0, uint256 quote1) = _quoteRemove();

        UniswapV3Lib.TokenAmounts memory min = UniswapV3Lib.TokenAmounts({
            amount0 : quote0 * 999 / 1000,
            amount1 : quote1 * 999 / 1000
        });

        _nudgeSpotUp();

        (uint256 actual0, uint256 actual1) = _quoteRemove();

        emit log_named_uint("quote0 ", quote0);
        emit log_named_uint("quote1 ", quote1);
        emit log_named_uint("actual0", actual0);
        emit log_named_uint("actual1", actual1);

        assertLt(actual0, quote0);
        assertGt(actual1, quote1);
        assertGe(actual0, min.amount0);
        assertLt(min.amount1, _threshold(actual1, TIGHT));
        assertGe(min.amount1, _threshold(actual1, LOOSE));

        vm.prank(relayer);
        vm.expectRevert("UniswapV3Lib/min-amount-below-bound");
        mainnetController.removeLiquidityUniswapV3(_getPool(), tokenId, liquidity, min, block.timestamp + 1 hours);

        vm.prank(GROVE_PROXY);
        mainnetController.setMaxSlippage(_getPool(), LOOSE);

        (uint256 amount0, uint256 amount1) = _removeLiquidity(min);

        assertEq(amount0, actual0);
        assertEq(amount1, actual1);
    }

    function test_poc_swapStillBoundedByTightSwapMaxSlippage() public {
        vm.prank(GROVE_PROXY);
        mainnetController.setMaxSlippage(_getPool(), LOOSE);

        (,,, uint64 swapMaxSlippage) = mainnetController.uniswapV3PoolParams(_getPool());
        assertEq(swapMaxSlippage, TIGHT);

        _pushSpot(twapTick - 50);

        uint256 amountIn = _units(token0, 10_000);
        deal(address(token0), address(almProxy), amountIn);

        uint256 snapshot = vm.snapshotState();

        vm.prank(GROVE_PROXY);
        mainnetController.setUniswapV3SwapMaxSlippage(_getPool(), uint64(LOOSE));

        uint256 amountOut = _swap(address(token0), amountIn, 1);

        vm.revertToState(snapshot);

        emit log_named_uint("amountIn        ", amountIn);
        emit log_named_uint("amountOut       ", amountOut);
        emit log_named_uint("tight threshold ", _threshold(amountIn, TIGHT));
        emit log_named_uint("loose threshold ", _threshold(amountIn, LOOSE));

        assertLt(amountOut, _threshold(amountIn, TIGHT));
        assertGe(amountOut, _threshold(amountIn, LOOSE));

        vm.prank(relayer);
        vm.expectRevert("UniswapV3Lib/min-amount-out-too-low");
        mainnetController.swapUniswapV3(_getPool(), address(token0), amountIn, 1, 200);
    }

}
