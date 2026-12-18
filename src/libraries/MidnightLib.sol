// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.21;

import { IERC20 } from "openzeppelin-contracts/contracts/interfaces/IERC20.sol";

import { IALMProxy }                from "../interfaces/IALMProxy.sol";
import { IRateLimits }              from "../interfaces/IRateLimits.sol";
import { IMidnight, Market, Offer } from "../interfaces/MidnightInterfaces.sol";

import { ERC20Lib }                  from "./common/ERC20Lib.sol";
import { MidnightIdLib }             from "./midnight/MidnightIdLib.sol";
import { MidnightTickLib, MAX_TICK } from "./midnight/MidnightTickLib.sol";

import { RateLimitHelpers } from "../RateLimitHelpers.sol";

interface IMidnightTakeBufferLike {
    function approve(address token) external;
    function midnight() external view returns (address);
    function proxy() external view returns (address);
}

library MidnightLib {

    /**********************************************************************************************/
    /*** Constants                                                                              ***/
    /**********************************************************************************************/

    bytes32 public constant LIMIT_MIDNIGHT_BUY           = keccak256("LIMIT_MIDNIGHT_BUY");
    bytes32 public constant LIMIT_MIDNIGHT_REDEEM        = keccak256("LIMIT_MIDNIGHT_REDEEM");
    bytes32 public constant LIMIT_MIDNIGHT_SELL          = keccak256("LIMIT_MIDNIGHT_SELL");
    bytes32 public constant LIMIT_MIDNIGHT_STRATEGY_BUY  = keccak256("LIMIT_MIDNIGHT_STRATEGY_BUY");
    bytes32 public constant LIMIT_MIDNIGHT_STRATEGY_SELL = keccak256("LIMIT_MIDNIGHT_STRATEGY_SELL");

    uint32 public constant MAX_CONTINUOUS_FEE = uint32(uint256(0.01e18) / uint256(365 days));

    uint256 internal constant WAD           = 1e18;
    uint256 internal constant YEAR          = 365 days;
    uint256 internal constant YIELD_BP_RATE = 1e14;  // one basis point per year, WAD
    uint256 internal constant FEE_CBP_RATE  = 1e12;  // one centi-basis point per year, WAD

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    event MidnightMarketConfigSet(
        bytes32 indexed marketId,
        address loanToken,
        uint256 maturity,
        uint16  maxBuyTick,
        uint16  minSellTick,
        uint16  minBuyYield,
        uint16  maxSellYield,
        uint16  maxContinuousFee,
        uint128 maxLossFactor,
        uint256 maxMakeOfferSize
    );

    /**********************************************************************************************/
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    struct MarketConfig {
        uint16  maxBuyTick;
        uint16  minSellTick;       // non-zero marks the market as onboarded
        uint16  minBuyYield;       // basis points a year
        uint16  maxSellYield;      // basis points a year
        uint16  maxContinuousFee;  // centi-basis points a year
        uint128 maxLossFactor;     // fraction of type(uint128).max
        uint128 maxMakeOfferSize;
        uint64  maturity;
        address loanToken;
    }

    struct TakeParams {
        IALMProxy    proxy;
        IRateLimits  rateLimits;
        address      midnight;
        address      takeBuffer;
        bytes32      marketId;
        MarketConfig config;
        Offer        offer;
        bytes        ratifierData;
        uint256      units;
        uint256      assetsBound;  // maxAssetsIn when buying, minAssetsOut when selling
    }

    struct TakeContext {
        bool    selling;
        uint256 tickBound;
        uint256 yieldBound;
        uint256 settlementFee;
    }

    struct FundFillParams {
        IALMProxy    proxy;
        IRateLimits  rateLimits;
        address      midnight;
        bytes32      marketId;
        MarketConfig config;
        address      strategy;
        bool         buy;
        uint256      assets;
        uint256      units;
        uint256      pendingFee;
    }

    struct RedeemParams {
        IALMProxy    proxy;
        IRateLimits  rateLimits;
        address      midnight;
        address      takeBuffer;
        bytes32      marketId;
        MarketConfig config;
        uint256      units;
        uint256      minAssetsOut;
    }

    /**********************************************************************************************/
    /*** Config functions                                                                       ***/
    /**********************************************************************************************/

    function setMarketConfig(
        mapping(bytes32 => MarketConfig) storage configs,
        address                                  midnight,
        Market calldata                          market,
        uint16                                   maxBuyTick,
        uint16                                   minSellTick,
        uint16                                   minBuyYield,
        uint16                                   maxSellYield,
        uint16                                   maxContinuousFee,
        uint128                                  maxLossFactor,
        uint256                                  maxMakeOfferSize
    )
        external
    {
        _validateMarket(market, midnight);

        bytes32 marketId = MidnightIdLib.toId(market);

        MarketConfig storage config = configs[marketId];

        config.maxBuyTick       = maxBuyTick;
        config.minSellTick      = minSellTick;
        config.minBuyYield      = minBuyYield;
        config.maxSellYield     = maxSellYield;
        config.maxContinuousFee = maxContinuousFee;
        config.maxLossFactor    = maxLossFactor;

        _validateMarketConfig(config, maxMakeOfferSize);

        _requireMarketId(IMidnight(midnight).toMarket(marketId), marketId);

        config.maxMakeOfferSize = uint128(maxMakeOfferSize);
        config.maturity         = uint64(market.maturity);
        config.loanToken        = market.loanToken;

        _emitMarketConfigSet(marketId, config);
    }

    function _validateMarket(Market calldata market, address midnight) internal pure {
        require(market.midnight == midnight,         "MidnightLib/invalid-midnight");
        require(market.maturity <= type(uint64).max, "MidnightLib/maturity-oob");
    }

    function _validateMarketConfig(MarketConfig memory config, uint256 maxMakeOfferSize)
        internal pure
    {
        require(config.maxBuyTick <= MAX_TICK, "MidnightLib/max-buy-tick-oob");

        require(
            config.minSellTick != 0 &&
            config.minSellTick <= MAX_TICK &&
            MidnightTickLib.tickToPrice(config.minSellTick) != 0,
            "MidnightLib/min-sell-tick-oob"
        );

        require(
            _continuousFeePerSecond(config.maxContinuousFee) <= MAX_CONTINUOUS_FEE,
            "MidnightLib/max-continuous-fee-oob"
        );

        require(config.maxSellYield != 0, "MidnightLib/max-sell-yield-not-set");

        require(maxMakeOfferSize <= type(uint128).max, "MidnightLib/max-offer-size-oob");
    }

    function _emitMarketConfigSet(bytes32 marketId, MarketConfig storage config) private {
        emit MidnightMarketConfigSet(
            marketId,
            config.loanToken,
            config.maturity,
            config.maxBuyTick,
            config.minSellTick,
            config.minBuyYield,
            config.maxSellYield,
            config.maxContinuousFee,
            config.maxLossFactor,
            config.maxMakeOfferSize
        );
    }

    function validatePeriphery(address target, address proxy, address midnight, bool strategy)
        external view
    {
        if (strategy) {
            require(target != address(0), "FC/midnight-strategy-zero-address");

            require(
                IMidnightTakeBufferLike(target).proxy() == proxy,
                "FC/midnight-strategy-invalid-proxy"
            );

            require(
                IMidnightTakeBufferLike(target).midnight() == midnight,
                "FC/midnight-strategy-invalid-midnight"
            );
        } else {
            require(target != address(0), "FC/midnight-take-buffer-zero-address");

            require(
                IMidnightTakeBufferLike(target).proxy() == proxy,
                "FC/midnight-take-buffer-invalid-proxy"
            );

            require(
                IMidnightTakeBufferLike(target).midnight() == midnight,
                "FC/midnight-take-buffer-invalid-midnight"
            );
        }
    }

    /**********************************************************************************************/
    /*** Taker functions                                                                        ***/
    /**********************************************************************************************/

    function buy(TakeParams memory params) external returns (uint256 assetsSpent) {
        require(params.config.maxBuyTick != 0, "MidnightLib/buy-not-enabled");
        require(params.assetsBound != 0,       "MidnightLib/max-assets-in-not-set");

        require(params.takeBuffer != address(0), "MidnightLib/take-buffer-not-set");

        Market memory market = params.offer.market;

        require(market.midnight == params.midnight, "MidnightLib/invalid-midnight");

        _requireMarketId(market, params.marketId);

        TakeContext memory ctx;

        {
            uint256 continuousFee = IMidnight(market.midnight).continuousFee(params.marketId);

            _validateBuyMarketState(market.midnight, params.marketId, params.config, continuousFee);

            uint256 timeToMaturity = _timeToMaturity(params.config.maturity);

            ( uint256 tickBound, uint256 yieldBound ) =
                _buyBounds(params.config, timeToMaturity, continuousFee);

            ctx = TakeContext({
                selling       : false,
                tickBound     : tickBound,
                yieldBound    : yieldBound,
                settlementFee : _settlementFee(market.midnight, params.marketId, timeToMaturity)
            });
        }

        ( uint256 creditBefore, ) = _position(market, params.marketId, address(params.proxy));

        ( uint256 bufferBefore, uint256 buyerAssets, ) = _take(params, ctx);

        uint256 bufferAfter = IERC20(market.loanToken).balanceOf(params.takeBuffer);

        require(bufferAfter <= bufferBefore, "MidnightLib/buffer-balance-increased");

        assetsSpent = bufferBefore - bufferAfter;

        require(assetsSpent <= params.assetsBound, "MidnightLib/max-assets-in-exceeded");
        require(assetsSpent == buyerAssets,        "MidnightLib/buyer-assets-mismatch");

        _pullTakeBuffer(params.proxy, market.loanToken, params.takeBuffer);

        ( uint256 creditAfter, ) = _position(market, params.marketId, address(params.proxy));

        require(creditAfter == creditBefore + params.units, "MidnightLib/credit-delta-mismatch");

        _requireDebtFree(market.midnight, params.marketId, address(params.proxy));

        params.rateLimits.triggerRateLimitDecrease(
            RateLimitHelpers.makeBytes32Key(LIMIT_MIDNIGHT_BUY, params.marketId),
            assetsSpent
        );
    }

    function sell(TakeParams memory params) external returns (uint256 assetsReceived) {
        require(params.config.minSellTick != 0, "MidnightLib/sell-not-enabled");
        require(params.assetsBound != 0,        "MidnightLib/min-assets-out-not-set");

        require(params.takeBuffer != address(0), "MidnightLib/take-buffer-not-set");

        Market memory market = params.offer.market;

        require(market.midnight == params.midnight, "MidnightLib/invalid-midnight");

        _requireMarketId(market, params.marketId);

        uint256 timeToMaturity = _timeToMaturity(params.config.maturity);

        ( uint256 creditBefore, uint256 pendingFee ) =
            _position(market, params.marketId, address(params.proxy));

        // Credit drifts down with fee accrual and slashing; the excess would be naked debt.
        if (params.units > creditBefore) params.units = creditBefore;

        require(params.units != 0, "MidnightLib/no-credit-to-sell");

        TakeContext memory ctx;

        {
            uint256 feePerUnit = pendingFee * WAD / creditBefore;

            ( uint256 tickBound, uint256 yieldBound ) =
                _sellBounds(params.config, timeToMaturity, feePerUnit);

            ctx = TakeContext({
                selling       : true,
                tickBound     : tickBound,
                yieldBound    : yieldBound,
                settlementFee : _settlementFee(market.midnight, params.marketId, timeToMaturity)
            });
        }

        ( uint256 bufferBefore, , uint256 sellerAssets ) = _take(params, ctx);

        assetsReceived = IERC20(market.loanToken).balanceOf(params.takeBuffer) - bufferBefore;

        require(assetsReceived == sellerAssets,       "MidnightLib/seller-assets-mismatch");
        require(assetsReceived >= params.assetsBound, "MidnightLib/min-assets-out-not-met");

        _pullTakeBuffer(params.proxy, market.loanToken, params.takeBuffer);

        ( uint256 creditAfter, ) = _position(market, params.marketId, address(params.proxy));

        require(creditBefore == creditAfter + params.units, "MidnightLib/credit-delta-mismatch");

        _requireDebtFree(market.midnight, params.marketId, address(params.proxy));

        params.rateLimits.triggerRateLimitDecrease(
            RateLimitHelpers.makeBytes32Key(LIMIT_MIDNIGHT_SELL, params.marketId),
            assetsReceived
        );
    }

    function redeem(RedeemParams memory params) external returns (uint256 assetsWithdrawn) {
        require(params.config.minSellTick != 0, "MidnightLib/market-not-onboarded");
        require(params.minAssetsOut != 0,       "MidnightLib/min-assets-out-not-set");

        require(params.takeBuffer != address(0), "MidnightLib/take-buffer-not-set");

        bytes32       marketId = params.marketId;
        Market memory market   = IMidnight(params.midnight).toMarket(marketId);

        require(market.midnight == params.midnight, "MidnightLib/invalid-midnight");

        _requireMarketId(market, marketId);

        ( uint256 credit, ) = _position(market, marketId, address(params.proxy));

        uint256 units        = params.units;
        uint256 withdrawable = IMidnight(market.midnight).withdrawable(marketId);

        if (units > credit)       units = credit;
        if (units > withdrawable) units = withdrawable;

        require(units != 0, "MidnightLib/zero-units");

        uint256 bufferBefore = IERC20(market.loanToken).balanceOf(params.takeBuffer);

        params.proxy.doCall(
            market.midnight,
            abi.encodeCall(
                IMidnight.withdraw,
                (market, units, address(params.proxy), params.takeBuffer)
            )
        );

        assetsWithdrawn = IERC20(market.loanToken).balanceOf(params.takeBuffer) - bufferBefore;

        require(assetsWithdrawn >= params.minAssetsOut, "MidnightLib/min-assets-out-not-met");

        _pullTakeBuffer(params.proxy, market.loanToken, params.takeBuffer);

        _requireDebtFree(market.midnight, marketId, address(params.proxy));

        params.rateLimits.triggerRateLimitDecrease(
            RateLimitHelpers.makeBytes32Key(LIMIT_MIDNIGHT_REDEEM, marketId),
            assetsWithdrawn
        );
    }

    /**********************************************************************************************/
    /*** Maker functions                                                                        ***/
    /**********************************************************************************************/

    function fundFill(FundFillParams memory params) external returns (uint256 assetsFunded) {
        MarketConfig memory config = params.config;

        require(config.maxMakeOfferSize != 0, "MidnightLib/make-not-enabled");
        require(params.assets != 0,           "MidnightLib/zero-assets");
        require(params.units  != 0,           "MidnightLib/zero-units");

        require(
            params.assets <= config.maxMakeOfferSize,
            "MidnightLib/offer-size-too-large"
        );

        uint256 timeToMaturity = _timeToMaturity(config.maturity);

        if (params.buy) {
            _fundFillBuy(params, timeToMaturity);
            assetsFunded = params.assets;
        } else {
            assetsFunded = _fundFillSell(params, timeToMaturity);
        }
    }

    function _fundFillBuy(FundFillParams memory params, uint256 timeToMaturity) internal {
        MarketConfig memory config = params.config;

        bytes32 marketId = params.marketId;

        uint256 continuousFee = IMidnight(params.midnight).continuousFee(marketId);

        _validateBuyMarketState(params.midnight, marketId, config, continuousFee);

        ( uint256 tickBound, uint256 yieldBound ) =
            _buyBounds(config, timeToMaturity, continuousFee);

        require(
            params.assets * WAD <= params.units * tickBound,
            "MidnightLib/fill-price-too-high"
        );
        require(
            params.assets * WAD <= params.units * yieldBound,
            "MidnightLib/fill-yield-too-low"
        );

        _decreaseStrategyLimit(
            params.rateLimits, LIMIT_MIDNIGHT_STRATEGY_BUY, params.strategy, marketId, params.assets
        );

        _decreaseLimit(params.rateLimits, LIMIT_MIDNIGHT_BUY, marketId, params.assets);

        ERC20Lib.transfer(params.proxy, config.loanToken, params.strategy, params.assets);
    }

    function _fundFillSell(FundFillParams memory params, uint256 timeToMaturity)
        internal returns (uint256 measured)
    {
        MarketConfig memory config = params.config;

        bytes32 marketId = params.marketId;

        measured = IERC20(config.loanToken).balanceOf(params.strategy);

        require(measured >= params.assets, "MidnightLib/proceeds-below-reported");

        Market memory market = IMidnight(params.midnight).toMarket(marketId);

        market.midnight = params.midnight;

        ( uint256 creditPost, uint256 carriedFee ) =
            _position(market, marketId, address(params.proxy));

        uint256 feePerUnit =
            _sellFeePerUnit(creditPost, carriedFee, params.units, params.pendingFee);

        ( uint256 tickBound, uint256 yieldBound ) = _sellBounds(config, timeToMaturity, feePerUnit);

        require(
            params.assets * WAD >= params.units * tickBound,
            "MidnightLib/fill-price-too-low"
        );
        require(
            params.assets * WAD >= params.units * yieldBound,
            "MidnightLib/fill-yield-too-high"
        );

        _requireDebtFree(params.midnight, marketId, address(params.proxy));

        _decreaseStrategyLimit(
            params.rateLimits, LIMIT_MIDNIGHT_STRATEGY_SELL, params.strategy, marketId, measured
        );

        _decreaseLimit(params.rateLimits, LIMIT_MIDNIGHT_SELL, marketId, measured);

        ERC20Lib.transferFrom(
            params.proxy, config.loanToken, params.strategy, address(params.proxy), measured
        );
    }

    /**********************************************************************************************/
    /*** Internal functions                                                                     ***/
    /**********************************************************************************************/

    function _take(TakeParams memory params, TakeContext memory ctx)
        internal returns (uint256 bufferBefore, uint256 buyerAssets, uint256 sellerAssets)
    {
        Offer memory offer = params.offer;

        require(offer.buy == ctx.selling, "MidnightLib/invalid-offer-direction");
        require(params.units != 0,        "MidnightLib/zero-units");

        uint256 price = MidnightTickLib.tickToPrice(offer.tick);

        if (ctx.selling) {
            // The fee is taken out of the proceeds, so both floors bind on the gross price.
            require(
                price >= ctx.tickBound + ctx.settlementFee,
                "MidnightLib/sell-price-too-low"
            );
            require(
                price >= ctx.yieldBound + ctx.settlementFee,
                "MidnightLib/sell-yield-too-high"
            );
        } else {
            // The fee is paid on top of the price, so both ceilings bind on the all-in cost.
            require(
                price + ctx.settlementFee <= ctx.tickBound,
                "MidnightLib/buy-price-too-high"
            );
            require(
                price + ctx.settlementFee <= ctx.yieldBound,
                "MidnightLib/buy-yield-too-low"
            );

            // Paying ourselves would charge the buy limit for assets that come straight back.
            require(
                offer.receiverIfMakerIsSeller != address(params.proxy),
                "MidnightLib/invalid-offer-receiver"
            );

            ERC20Lib.transfer(params.proxy, offer.market.loanToken, params.takeBuffer, params.assetsBound);
        }

        bufferBefore = IERC20(offer.market.loanToken).balanceOf(params.takeBuffer);

        bytes memory result = params.proxy.doCall(
            offer.market.midnight,
            abi.encodeCall(
                IMidnight.take,
                (
                    offer,
                    params.ratifierData,
                    params.units,
                    address(params.proxy),
                    ctx.selling ? params.takeBuffer : address(0),
                    ctx.selling ? address(0) : params.takeBuffer,
                    new bytes(0)
                )
            )
        );

        ( buyerAssets, sellerAssets ) = abi.decode(result, (uint256, uint256));
    }

    function _pullTakeBuffer(IALMProxy proxy, address loanToken, address takeBuffer) internal {
        ERC20Lib.transferFrom(
            proxy, loanToken, takeBuffer, address(proxy), IERC20(loanToken).balanceOf(takeBuffer)
        );
    }

    function _continuousFeePerSecond(uint256 cbpsPerYear) internal pure returns (uint256) {
        return cbpsPerYear * FEE_CBP_RATE / YEAR;
    }

    function _validateBuyMarketState(
        address             midnight,
        bytes32             marketId,
        MarketConfig memory config,
        uint256             continuousFee
    )
        internal view
    {
        require(
            continuousFee <= _continuousFeePerSecond(config.maxContinuousFee),
            "MidnightLib/continuous-fee-too-high"
        );

        require(
            IMidnight(midnight).lossFactor(marketId) <= config.maxLossFactor,
            "MidnightLib/loss-factor-too-high"
        );
    }

    function _buyBounds(MarketConfig memory config, uint256 timeToMaturity, uint256 continuousFee)
        internal pure returns (uint256 tickBound, uint256 yieldBound)
    {
        tickBound  = MidnightTickLib.tickToPrice(config.maxBuyTick);
        yieldBound = _maxBuyPrice(config.minBuyYield, timeToMaturity, continuousFee);
    }

    function _sellBounds(MarketConfig memory config, uint256 timeToMaturity, uint256 feePerUnit)
        internal pure returns (uint256 tickBound, uint256 yieldBound)
    {
        tickBound  = MidnightTickLib.tickToPrice(config.minSellTick);
        yieldBound = _minSellPrice(config.maxSellYield, timeToMaturity, WAD, feePerUnit);
    }

    function _maxBuyPrice(uint256 minYield, uint256 timeToMaturity, uint256 continuousFee)
        internal pure returns (uint256)
    {
        return _yieldPrice(minYield, timeToMaturity, continuousFee * timeToMaturity, false);
    }

    function _minSellPrice(
        uint256 maxYield,
        uint256 timeToMaturity,
        uint256 credit,
        uint256 pendingFee
    )
        internal pure returns (uint256)
    {
        if (credit == 0) return WAD;

        return _yieldPrice(maxYield, timeToMaturity, pendingFee * WAD / credit, true);
    }

    function _sellFeePerUnit(
        uint256 creditPost,
        uint256 carriedFee,
        uint256 units,
        uint256 reportedFee
    )
        internal pure returns (uint256 feePerUnit)
    {
        if (creditPost == 0) return 0;

        feePerUnit = carriedFee * WAD / creditPost;

        uint256 reportedFeePerUnit = reportedFee * WAD / units;

        if (reportedFeePerUnit < feePerUnit) feePerUnit = reportedFeePerUnit;
    }

    // Rounds against the caller: down for the buy ceiling, up for the sell floor.
    function _yieldPrice(
        uint256 yieldBp,
        uint256 timeToMaturity,
        uint256 pendingFeePerUnit,
        bool    roundUp
    )
        private pure returns (uint256)
    {
        // Midnight caps maturity and the continuous fee, so the pending fee stays below par.
        uint256 numerator   = (WAD - pendingFeePerUnit) * YEAR * WAD;
        uint256 denominator = YEAR * WAD + yieldBp * YIELD_BP_RATE * timeToMaturity;

        return roundUp ? (numerator + denominator - 1) / denominator : numerator / denominator;
    }

    function _requireMarketId(Market memory market, bytes32 marketId) internal pure {
        require(MidnightIdLib.toId(market) == marketId, "MidnightLib/market-mismatch");
    }

    function _timeToMaturity(uint256 maturity) internal view returns (uint256) {
        return maturity > block.timestamp ? maturity - block.timestamp : 0;
    }

    function _settlementFee(address midnight, bytes32 marketId, uint256 timeToMaturity)
        internal view returns (uint256)
    {
        return IMidnight(midnight).settlementFee(marketId, timeToMaturity);
    }

    function _position(Market memory market, bytes32 marketId, address user)
        internal view returns (uint256 credit, uint256 pendingFee)
    {
        ( credit, pendingFee, ) =
            IMidnight(market.midnight).updatePositionView(market, marketId, user);
    }

    function _requireDebtFree(address midnight, bytes32 marketId, address user) internal view {
        require(IMidnight(midnight).debt(marketId, user) == 0, "MidnightLib/debt-not-zero");
    }

    function _decreaseLimit(
        IRateLimits rateLimits,
        bytes32     rateLimitId,
        bytes32     marketId,
        uint256     amount
    )
        internal
    {
        rateLimits.triggerRateLimitDecrease(
            RateLimitHelpers.makeBytes32Key(rateLimitId, marketId),
            amount
        );
    }

    function _decreaseStrategyLimit(
        IRateLimits rateLimits,
        bytes32     rateLimitId,
        address     strategy,
        bytes32     marketId,
        uint256     amount
    )
        internal
    {
        rateLimits.triggerRateLimitDecrease(
            RateLimitHelpers.makeAddressBytes32Key(rateLimitId, strategy, marketId),
            amount
        );
    }

}
