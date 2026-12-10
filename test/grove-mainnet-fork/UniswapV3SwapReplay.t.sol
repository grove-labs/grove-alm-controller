// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity >=0.8.0;

import "forge-std/Test.sol";

import { IERC20 } from "forge-std/interfaces/IERC20.sol";

import { Ethereum } from "grove-address-registry/Ethereum.sol";

import { FullMath } from "lib/dss-allocator/src/funnels/uniV3/FullMath.sol";

import { ALMProxy }          from "../../src/ALMProxy.sol";
import { MainnetController } from "../../src/MainnetController.sol";
import { RateLimits }        from "../../src/RateLimits.sol";

interface ILegacyMainnetControllerLike {
    function proxy() external view returns (address);
    function rateLimits() external view returns (address);
    function vault() external view returns (address);
    function psm() external view returns (address);
    function daiUsds() external view returns (address);
    function cctp() external view returns (address);
    function uniswapV3Router() external view returns (address);
    function uniswapV3PositionManager() external view returns (address);
    function maxSlippages(address pool) external view returns (uint256);
    function uniswapV3PoolParams(address pool) external view returns (uint24, int24, int24, uint32);
}

abstract contract UniswapV3SwapReplayTestBase is Test {

    MainnetController internal controller;
    RateLimits        internal rateLimits;

    function _upgradeController() internal {
        ILegacyMainnetControllerLike legacy = ILegacyMainnetControllerLike(Ethereum.ALM_CONTROLLER);

        assertEq(legacy.proxy(),                    Ethereum.ALM_PROXY);
        assertEq(legacy.uniswapV3Router(),          Ethereum.UNISWAP_V3_SWAP_ROUTER_02);
        assertEq(legacy.uniswapV3PositionManager(), Ethereum.UNISWAP_V3_POSITION_MANAGER);

        controller = new MainnetController(
            Ethereum.GROVE_PROXY,
            legacy.proxy(),
            legacy.rateLimits(),
            legacy.vault(),
            legacy.psm(),
            legacy.daiUsds(),
            legacy.cctp(),
            legacy.uniswapV3Router(),
            legacy.uniswapV3PositionManager()
        );

        ALMProxy proxy = ALMProxy(payable(legacy.proxy()));
        rateLimits     = RateLimits(legacy.rateLimits());

        (uint24 maxTickDelta, int24 lowerTickBound, int24 upperTickBound, uint32 twapSecondsAgo)
            = legacy.uniswapV3PoolParams(Ethereum.UNISWAP_V3_AUSD_USDC);

        vm.startPrank(Ethereum.GROVE_PROXY);
        proxy.grantRole(proxy.CONTROLLER(), address(controller));
        rateLimits.grantRole(rateLimits.CONTROLLER(), address(controller));
        controller.grantRole(controller.RELAYER(), Ethereum.GROVE_SECONDARY_RELAYER_OPERATOR);

        controller.setMaxSlippage(Ethereum.UNISWAP_V3_AUSD_USDC, legacy.maxSlippages(Ethereum.UNISWAP_V3_AUSD_USDC));
        controller.setUniswapV3SwapMaxSlippage(
            Ethereum.UNISWAP_V3_AUSD_USDC,
            uint64(legacy.maxSlippages(Ethereum.UNISWAP_V3_AUSD_USDC))
        );
        controller.setUniswapV3PoolMaxTickDelta(Ethereum.UNISWAP_V3_AUSD_USDC, maxTickDelta);
        controller.setUniswapV3AddLiquidityLowerTickBound(Ethereum.UNISWAP_V3_AUSD_USDC, lowerTickBound);
        controller.setUniswapV3AddLiquidityUpperTickBound(Ethereum.UNISWAP_V3_AUSD_USDC, upperTickBound);
        controller.setUniswapV3TwapSecondsAgo(Ethereum.UNISWAP_V3_AUSD_USDC, twapSecondsAgo);
        vm.stopPrank();

        (,,, uint64 swapMaxSlippage) = controller.uniswapV3PoolParams(Ethereum.UNISWAP_V3_AUSD_USDC);

        assertEq(controller.maxSlippages(Ethereum.UNISWAP_V3_AUSD_USDC), 0.999e18);
        assertEq(swapMaxSlippage,                                         0.999e18);
    }

    function _threshold(address tokenIn, uint256 amountSpent) internal view returns (uint256) {
        address tokenOut = tokenIn == Ethereum.AUSD ? Ethereum.USDC : Ethereum.AUSD;
        (,,, uint64 swapMaxSlippage) = controller.uniswapV3PoolParams(Ethereum.UNISWAP_V3_AUSD_USDC);
        return FullMath.mulDiv(
            amountSpent * 10 ** IERC20(tokenOut).decimals(),
            swapMaxSlippage,
            10 ** IERC20(tokenIn).decimals() * 1e18
        );
    }

}

contract MainnetControllerUniswapV3SwapReplayTest is UniswapV3SwapReplayTestBase {

    struct Replay {
        bytes32 txHash;
        address tokenIn;
        uint256 amountIn;
        uint256 minAmountOut;
        uint24  tickDelta;
        uint256 amountOut;
        bytes[] priorCalls;
    }

    function _replay(Replay memory r) internal {
        vm.createSelectFork(getChain("mainnet").rpcUrl, r.txHash);

        _upgradeController();

        vm.startPrank(Ethereum.GROVE_SECONDARY_RELAYER_OPERATOR);

        for (uint256 i; i < r.priorCalls.length; ++i) {
            ( bool success, ) = Ethereum.ALM_CONTROLLER.call(r.priorCalls[i]);
            assertTrue(success);
        }

        uint256 balanceInBefore = IERC20(r.tokenIn).balanceOf(Ethereum.ALM_PROXY);

        uint256 amountOut = controller.swapUniswapV3(
            Ethereum.UNISWAP_V3_AUSD_USDC,
            r.tokenIn,
            r.amountIn,
            r.minAmountOut,
            r.tickDelta
        );

        vm.stopPrank();

        uint256 amountSpent = balanceInBefore - IERC20(r.tokenIn).balanceOf(Ethereum.ALM_PROXY);

        assertEq(amountSpent, r.amountIn);
        assertEq(amountOut,   r.amountOut);
        assertGe(amountOut,   _threshold(r.tokenIn, amountSpent));
    }

    function _noPriorCalls() internal pure returns (bytes[] memory) {
        return new bytes[](0);
    }

    function _usdcFunding(uint256 usdsToMint, uint256 usdcToSwap) internal pure returns (bytes[] memory calls) {
        calls = new bytes[](2);
        calls[0] = abi.encodeWithSignature("mintUSDS(uint256)",       usdsToMint);
        calls[1] = abi.encodeWithSignature("swapUSDSToUSDC(uint256)", usdcToSwap);
    }

    function test_replay_worstRealizedRate_0xcb944cf8() public {
        _replay(Replay({
            txHash       : 0xcb944cf8c9281b9d9a3693b842ebd936dc6e006d6bbe19ce5cc5b8fe2fd4d6df,
            tokenIn      : Ethereum.AUSD,
            amountIn     : 328599319672,
            minAmountOut : 328243508734,
            tickDelta    : 10,
            amountOut    : 328407744717,
            priorCalls   : _noPriorCalls()
        }));
    }

    function test_replay_quoteBasedMin_0x82347ee0() public {
        _replay(Replay({
            txHash       : 0x82347ee0d1e03df6b9724b6ae10a65b441f41d16afb03954520841d0fd6e2545,
            tokenIn      : Ethereum.AUSD,
            amountIn     : 691497571558,
            minAmountOut : 690702307944,
            tickDelta    : 10,
            amountOut    : 691393701646,
            priorCalls   : _noPriorCalls()
        }));
    }

    function test_replay_flooredMin_0xa7ef9f25() public {
        _replay(Replay({
            txHash       : 0xa7ef9f2533e21a5f24d90a8cd4228e9543219db4e0548977f356ce3977518c32,
            tokenIn      : Ethereum.AUSD,
            amountIn     : 999839358929,
            minAmountOut : 998839519570,
            tickDelta    : 200,
            amountOut    : 999830305682,
            priorCalls   : _noPriorCalls()
        }));
    }

    function test_replay_flooredMin_usdcIn_0xdb961c17() public {
        _replay(Replay({
            txHash       : 0xdb961c175f54bebcfb0c237f372737454957a62b4993d30293414ec054a10f20,
            tokenIn      : Ethereum.USDC,
            amountIn     : 2679069457684,
            minAmountOut : 2676390388226,
            tickDelta    : 200,
            amountOut    : 2678830243450,
            priorCalls   : _usdcFunding(2679069457684e12, 2679069457684)
        }));
    }

}
