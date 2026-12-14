// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.21;

import { ERC20 } from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

import { ISwapRouter } from "../../../src/interfaces/UniswapV3Interfaces.sol";

contract MockDecimalsToken is ERC20 {

    uint8 internal immutable _decimals;

    constructor(uint8 decimals_) ERC20("Mock", "MOCK") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

}

contract MockUniswapV3Pool {

    address public immutable token0;
    address public immutable token1;

    uint24 public constant fee = 100;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function observe(uint32[] calldata)
        external
        pure
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives                       = new int56[](2);
        secondsPerLiquidityCumulativeX128s    = new uint160[](2);
        secondsPerLiquidityCumulativeX128s[1] = 1;
    }

}

contract MockUniswapV3SwapRouter {

    uint256 public amountSpent;
    uint256 public amountOut;

    function setResult(uint256 amountSpent_, uint256 amountOut_) external {
        amountSpent = amountSpent_;
        amountOut   = amountOut_;
    }

    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256)
    {
        require(amountSpent <= params.amountIn,       "MockRouter/spent-above-amount-in");
        require(amountOut >= params.amountOutMinimum, "Too little received");

        MockDecimalsToken(params.tokenIn).transferFrom(msg.sender, address(this), amountSpent);
        MockDecimalsToken(params.tokenOut).mint(params.recipient, amountOut);

        return amountOut;
    }

}
