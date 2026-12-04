// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.21;

import { MockERC20 } from "erc20-helpers/MockERC20.sol";

import { CollateralParams, IMidnight, Market, Offer } from "../../src/interfaces/MidnightInterfaces.sol";

import { MidnightLib }  from "../../src/libraries/MidnightLib.sol";
import { RateLimitIds } from "../../src/libraries/common/RateLimitIds.sol";

import { MidnightIdLib }             from "../../src/libraries/midnight/MidnightIdLib.sol";
import { MidnightTickLib, MAX_TICK } from "../../src/libraries/midnight/MidnightTickLib.sol";

import { MidnightTakeBuffer } from "../mocks/MidnightTakeBuffer.sol";

import "./ForkTestBase.t.sol";

interface IMidnightTestHarness {
    function configurator() external view returns (address);
    function consumed(address user, bytes32 group) external view returns (uint128);
    function isAuthorized(address onBehalf, address caller) external view returns (bool);
    function setFeeSetter(address newFeeSetter) external;
    function setMarketContinuousFee(bytes32 id, uint256 newContinuousFee) external;
    function setMarketSettlementFee(bytes32 id, uint256 index, uint256 newSettlementFee) external;
    function setIsAuthorized(address authorized, bool newIsAuthorized, address onBehalf) external;
    function tickSpacing(bytes32 id) external view returns (uint8);
    function touchMarket(Market memory market) external returns (bytes32);
    function supplyCollateral(Market memory market, uint256 collateralIndex, uint256 assets, address onBehalf)
        external;
    function repay(Market memory market, uint256 units, address onBehalf, address callback, bytes calldata data)
        external;
    function liquidate(
        Market  memory market,
        uint256 collateralIndex,
        uint256 seizedAssets,
        uint256 repaidUnits,
        address borrower,
        bool    postMaturityMode,
        address receiver,
        address callback,
        bytes   memory data
    ) external returns (uint256, uint256);
}

contract DummyRatifier {

    bytes32 constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    function isRatified(Offer memory, bytes memory, address) external pure returns (bytes32) {
        return CALLBACK_SUCCESS;
    }

}

contract FailingRatifier {

    function isRatified(Offer memory, bytes memory, address) external pure returns (bytes32) {
        return bytes32(0);
    }

}

contract MockOracle {

    uint256 public price;

    constructor(uint256 price_) {
        price = price_;
    }

    function setPrice(uint256 price_) external {
        price = price_;
    }

}

// Burns an extra amount from the payer on every pull, so the proxy loses more than it approved.
contract DrainingLoanToken is MockERC20 {

    address public payer;
    uint256 public drain;

    constructor(uint8 decimals_) MockERC20("Loan", "LOAN", decimals_) {}

    function setDrain(address payer_, uint256 drain_) external {
        payer = payer_;
        drain = drain_;
    }

    function transferFrom(address owner_, address recipient_, uint256 amount_)
        public override returns (bool)
    {
        super.transferFrom(owner_, recipient_, amount_);

        if (drain != 0 && owner_ == payer) _burn(payer, drain);

        return true;
    }

}

contract MidnightTestBase is ForkTestBase {

    using stdStorage for StdStorage;

    address constant MIDNIGHT = MIDNIGHT_BASE;

    uint256 constant LLTV               = 0.86e18;
    uint256 constant LIQUIDATION_CURSOR = 0.3e18;

    uint16 constant TICK_SPACING = 4;

    // tickToPrice(3372) is exactly 0.5e18, and price rises with the tick.
    uint16 constant TICK_98 = 4152;  // ~0.98
    uint16 constant TICK_99 = 4384;  // ~0.99

    uint256 constant MATURITY_PERIOD = 180 days;

    // Midnight's own ceiling: 1% a year, in centi-basis points.
    uint16 constant MAX_CONTINUOUS_FEE_CBP = 1_00_00;

    // Basis points a year, set wide enough that the tick bounds are what bind on the happy paths.
    uint16 constant MIN_BUY_YIELD  = 1_00;
    uint16 constant MAX_SELL_YIELD = 10_00;

    IMidnight            midnight = IMidnight(MIDNIGHT);
    IMidnightTestHarness harness  = IMidnightTestHarness(MIDNIGHT);

    MockERC20          loanToken;
    MockERC20          collateralToken;
    MockOracle         oracle;
    DummyRatifier      ratifier;
    MidnightTakeBuffer takeBuffer;

    address maker = makeAddr("maker");

    Market  market;
    bytes32 marketId;

    bytes32 buyKey;
    bytes32 sellKey;
    bytes32 redeemKey;

    uint256 loanUnit;
    uint256 collateralUnit;

    uint256 offerNonce;

    function _getBlock() internal pure override returns (uint256) {
        return 51_000_000;  // Midnight was deployed on Base at block 48,286,884
    }

    function _midnight() internal pure override returns (address) {
        return MIDNIGHT_BASE;
    }

    function _loanTokenDecimals()       internal virtual pure returns (uint8) { return 18; }
    function _collateralTokenDecimals() internal virtual pure returns (uint8) { return 18; }

    function _newLoanToken() internal virtual returns (MockERC20) {
        return new MockERC20("Loan", "LOAN", _loanTokenDecimals());
    }

    function setUp() public virtual override {
        super.setUp();

        loanUnit       = 10 ** _loanTokenDecimals();
        collateralUnit = 10 ** _collateralTokenDecimals();

        loanToken       = _newLoanToken();
        collateralToken = new MockERC20("Collateral", "COLL", _collateralTokenDecimals());

        oracle   = new MockOracle(1e36 * loanUnit / collateralUnit);
        ratifier = new DummyRatifier();

        // Assigned field by field because solc cannot copy an array of structs into storage.
        market.chainId   = block.chainid;
        market.midnight  = MIDNIGHT;
        market.loanToken = address(loanToken);
        market.maturity  = block.timestamp + MATURITY_PERIOD;

        market.collateralParams.push(CollateralParams({
            token             : address(collateralToken),
            lltv              : LLTV,
            liquidationCursor : LIQUIDATION_CURSOR,
            oracle            : address(oracle)
        }));

        marketId = harness.touchMarket(market);

        assertEq(marketId, MidnightIdLib.toId(market));

        loanToken.mint(maker, 100_000_000 * loanUnit);
        collateralToken.mint(maker, 100_000_000 * collateralUnit);

        vm.startPrank(maker);
        harness.setIsAuthorized(address(ratifier), true, maker);
        loanToken.approve(MIDNIGHT, type(uint256).max);
        collateralToken.approve(MIDNIGHT, type(uint256).max);
        harness.supplyCollateral(market, 0, 10_000_000 * collateralUnit, maker);
        vm.stopPrank();

        loanToken.mint(address(almProxy), 10_000_000 * loanUnit);

        takeBuffer = new MidnightTakeBuffer(MIDNIGHT, address(almProxy));

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightTakeBuffer(address(takeBuffer));

        _wireRateLimitsAndConfig();
    }

    function _wireRateLimitsAndConfig() internal {
        buyKey    = RateLimitHelpers.makeBytes32Key(MidnightLib.LIMIT_MIDNIGHT_BUY,    marketId);
        sellKey   = RateLimitHelpers.makeBytes32Key(MidnightLib.LIMIT_MIDNIGHT_SELL,   marketId);
        redeemKey = RateLimitHelpers.makeBytes32Key(MidnightLib.LIMIT_MIDNIGHT_REDEEM, marketId);

        vm.startPrank(GROVE_EXECUTOR);

        rateLimits.setRateLimitData(buyKey,    5_000_000 * loanUnit, (1_000_000 * loanUnit) / 1 days);
        rateLimits.setRateLimitData(sellKey,   5_000_000 * loanUnit, (1_000_000 * loanUnit) / 1 days);
        rateLimits.setRateLimitData(redeemKey, 5_000_000 * loanUnit, (1_000_000 * loanUnit) / 1 days);

        foreignController.setMidnightMarketConfig(
            market, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 0
        );

        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** Test helpers                                                                           ***/
    /**********************************************************************************************/

    function _offer(bool buy, uint256 tick, uint128 maxUnits) internal returns (Offer memory) {
        return _offer(buy, tick, maxUnits, bytes32(++offerNonce), address(ratifier));
    }

    function _offer(bool buy, uint256 tick, uint128 maxUnits, bytes32 group, address ratifier_)
        internal view returns (Offer memory)
    {
        return Offer({
            market                  : market,
            buy                     : buy,
            maker                   : maker,
            start                   : 0,
            expiry                  : block.timestamp + 1 days,
            tick                    : tick,
            group                   : group,
            callback                : address(0),
            callbackData            : new bytes(0),
            // Midnight rejects a non-zero receiver on the leg where the maker is not the seller.
            receiverIfMakerIsSeller : buy ? address(0) : maker,
            ratifier                : ratifier_,
            reduceOnly              : false,
            maxUnits                : maxUnits,
            maxAssets               : 0,
            continuousFeeCap        : type(uint256).max
        });
    }

    function _timeToMaturity() internal view returns (uint256) {
        return market.maturity > block.timestamp ? market.maturity - block.timestamp : 0;
    }

    function _settlementFee() internal view returns (uint256) {
        return midnight.settlementFee(marketId, _timeToMaturity());
    }

    function _buyerAssets(uint256 units, uint256 tick) internal view returns (uint256) {
        uint256 price = MidnightTickLib.tickToPrice(tick) + _settlementFee();

        return (units * price + 1e18 - 1) / 1e18;
    }

    function _sellerAssets(uint256 units, uint256 tick) internal view returns (uint256) {
        uint256 price = MidnightTickLib.tickToPrice(tick) - _settlementFee();

        return units * price / 1e18;
    }

    function _makerSellerAssets(uint256 units, uint256 tick) internal pure returns (uint256) {
        uint256 price = MidnightTickLib.tickToPrice(tick);

        return (units * price + 1e18 - 1) / 1e18;
    }

    function _setFees(uint256 settlementFeeIndex, uint256 settlementFee_, uint256 continuousFee_) internal {
        address configurator = harness.configurator();

        vm.prank(configurator);
        harness.setFeeSetter(address(this));

        if (settlementFee_ != 0) harness.setMarketSettlementFee(marketId, settlementFeeIndex, settlementFee_);
        if (continuousFee_ != 0) harness.setMarketContinuousFee(marketId, continuousFee_);
    }

    function _buy(Offer memory offer, uint256 units, uint256 maxAssetsIn) internal returns (uint256) {
        vm.prank(ALM_RELAYER);
        return foreignController.buyMidnight(marketId, offer, new bytes(0), units, maxAssetsIn);
    }

    function _sell(Offer memory offer, uint256 units, uint256 minAssetsOut) internal returns (uint256) {
        vm.prank(ALM_RELAYER);
        return foreignController.sellMidnight(marketId, offer, new bytes(0), units, minAssetsOut);
    }

    function _credit() internal view returns (uint256 credit) {
        ( credit, , ) = midnight.updatePositionView(market, marketId, address(almProxy));
    }

    function _setConfig(uint16 maxBuyTick, uint16 minSellTick, uint16 maxContinuousFee) internal {
        _setConfig(maxBuyTick, minSellTick, maxContinuousFee, 0);
    }

    function _setConfig(
        uint16  maxBuyTick,
        uint16  minSellTick,
        uint16  maxContinuousFee,
        uint128 maxLossFactor
    )
        internal
    {
        _setConfig(
            maxBuyTick, minSellTick, MIN_BUY_YIELD, MAX_SELL_YIELD, maxContinuousFee, maxLossFactor
        );
    }

    function _setConfig(
        uint16  maxBuyTick,
        uint16  minSellTick,
        uint16  minBuyYield,
        uint16  maxSellYield,
        uint16  maxContinuousFee,
        uint128 maxLossFactor
    )
        internal
    {
        // The setter writes every field, so the current maxMakeOfferSize is restated.
        uint256 maxMakeOfferSize = foreignController.midnightMarketConfigs(marketId).maxMakeOfferSize;

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightMarketConfig(
            market,
            maxBuyTick,
            minSellTick,
            minBuyYield,
            maxSellYield,
            maxContinuousFee,
            maxLossFactor,
            maxMakeOfferSize
        );
    }

    function _setYields(uint16 minBuyYield, uint16 maxSellYield) internal {
        _setConfig(TICK_99, TICK_98, minBuyYield, maxSellYield, MAX_CONTINUOUS_FEE_CBP, 0);
    }

    function _proxyBalance() internal view returns (uint256) {
        return loanToken.balanceOf(address(almProxy));
    }

    function _seedCredit(uint256 units) internal returns (uint256 assetsSpent) {
        return _buy(_offer(false, TICK_98, uint128(units)), units, _proxyBalance());
    }

    function _clearTakeBuffer() internal {
        stdstore
            .target(address(foreignController))
            .sig(foreignController.midnightTakeBuffer.selector)
            .checked_write(address(0));

        assertEq(foreignController.midnightTakeBuffer(), address(0));
    }

    function _repay(uint256 units) internal {
        vm.prank(maker);
        harness.repay(market, units, maker, address(0), "");
    }

    function _redeem(uint256 units, uint256 minAssetsOut) internal returns (uint256) {
        vm.prank(ALM_RELAYER);
        return foreignController.redeemMidnight(marketId, units, minAssetsOut);
    }

    function _mockDebt() internal {
        vm.mockCall(
            MIDNIGHT,
            abi.encodeWithSignature("debt(bytes32,address)", marketId, address(almProxy)),
            abi.encode(uint128(1))
        );
    }

}

contract ForeignControllerMidnightOnboardingTests is MidnightTestBase {

    function test_setMidnightMarketConfig_takeBufferNotSet() public {
        _clearTakeBuffer();

        vm.prank(GROVE_EXECUTOR);
        vm.expectRevert();
        foreignController.setMidnightMarketConfig(
            market, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 0
        );
    }

    function test_setMidnightMarketConfig_approvesLoanToken() public {
        MockERC20 otherToken = new MockERC20("Other", "OTHER", 18);

        Market memory otherMarket = market;
        otherMarket.loanToken = address(otherToken);

        harness.touchMarket(otherMarket);

        assertEq(otherToken.allowance(address(takeBuffer), address(almProxy)), 0);
        assertEq(otherToken.allowance(address(takeBuffer), MIDNIGHT),          0);

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightMarketConfig(
            otherMarket, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 0
        );

        assertEq(otherToken.allowance(address(takeBuffer), address(almProxy)), type(uint256).max);
        assertEq(otherToken.allowance(address(takeBuffer), MIDNIGHT),          type(uint256).max);

        assertEq(loanToken.allowance(address(takeBuffer), address(almProxy)), type(uint256).max);
        assertEq(loanToken.allowance(address(takeBuffer), MIDNIGHT),          type(uint256).max);
    }

}

contract ForeignControllerMidnightBuyFailureTests is MidnightTestBase {

    function test_buyMidnight_notRelayer() public {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            RELAYER
        ));
        foreignController.buyMidnight(marketId, _offer(false, TICK_98, 1e18), new bytes(0), 1e18, 1e18);
    }

    function test_buyMidnight_tickOutOfRange() public {
        vm.expectRevert("MidnightTickLib/tick-out-of-range");
        _buy(_offer(false, MAX_TICK + 1, 1e18), 1e18, type(uint256).max);
    }

    function test_buyMidnight_maxAssetsInNotSet() public {
        vm.expectRevert("MidnightLib/max-assets-in-not-set");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 0);
    }

    function test_buyMidnight_takeBufferNotSet() public {
        _clearTakeBuffer();

        vm.expectRevert("MidnightLib/take-buffer-not-set");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_zeroUnits() public {
        vm.expectRevert("MidnightLib/zero-units");
        _buy(_offer(false, TICK_98, 1e18), 0, 1e18);
    }

    function test_buyMidnight_buyNotEnabled() public {
        _setConfig(0, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/buy-not-enabled");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_marketNotOnboarded() public {
        Market memory otherMarket = market;
        otherMarket.maturity = market.maturity + 1 days;

        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.market = otherMarket;

        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/buy-not-enabled");
        foreignController.buyMidnight(
            MidnightIdLib.toId(otherMarket), offer, new bytes(0), 1e18, 1e18
        );
    }

    function test_buyMidnight_marketIdMismatch() public {
        Market memory otherMarket = market;
        otherMarket.maturity = market.maturity + 1 days;

        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.market = otherMarket;

        vm.expectRevert("MidnightLib/market-mismatch");
        _buy(offer, 1e18, 1e18);
    }

    // A fabricated term past WAD / continuousFee underflows the yield bound, so the id is bound
    // before that bound is derived.
    function test_buyMidnight_marketMismatchBeyondFeeHorizon() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.market.maturity = block.timestamp + 1e18 / MidnightLib.MAX_CONTINUOUS_FEE + 1;

        vm.expectRevert("MidnightLib/market-mismatch");
        _buy(offer, 1e18, type(uint256).max);
    }

    function test_buyMidnight_invalidMidnight() public {
        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.market.midnight = makeAddr("otherMidnight");

        vm.expectRevert("MidnightLib/invalid-midnight");
        _buy(offer, 1e18, 1e18);
    }

    function test_buyMidnight_invalidOfferDirection() public {
        vm.expectRevert("MidnightLib/invalid-offer-direction");
        _buy(_offer(true, TICK_98, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_priceTooHigh() public {
        _setConfig(TICK_98 - TICK_SPACING, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/buy-price-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_priceBoundIncludesSettlementFee() public {
        _setFees(5, 0.0025e18, 0);

        uint256 allInPrice = MidnightTickLib.tickToPrice(TICK_98) + _settlementFee();

        assertGt(_settlementFee(), 0);

        uint16 boundTick = TICK_98;
        while (MidnightTickLib.tickToPrice(boundTick) < allInPrice) boundTick++;

        assertGt(boundTick, TICK_98);

        _setConfig(boundTick - 1, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/buy-price-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        _setConfig(boundTick, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        assertEq(_buy(_offer(false, TICK_98, 1e18), 1e18, 1e18), _buyerAssets(1e18, TICK_98));
    }

    function test_buyMidnight_buyYieldTooLowBoundary() public {
        _setFees(5, 0.0025e18, 0);
        _setYields(4_00, MAX_SELL_YIELD);

        uint256 bound = MidnightLib._maxBuyPrice(4_00, _timeToMaturity(), 0) - _settlementFee();

        uint16 tick = TICK_99;
        while (MidnightTickLib.tickToPrice(tick) > bound) tick -= TICK_SPACING;

        Offer memory tooExpensive = _offer(false, tick + TICK_SPACING, 1e18);

        vm.expectRevert("MidnightLib/buy-yield-too-low");
        _buy(tooExpensive, 1e18, type(uint256).max);

        assertEq(_buy(_offer(false, tick, 1e18), 1e18, _proxyBalance()), _buyerAssets(1e18, tick));
    }

    // The same offer stops clearing once a continuous fee is live: it eats into what the unit
    // returns, so the same yield ceiling now allows less for it.
    function test_buyMidnight_buyYieldNetsContinuousFee() public {
        _setYields(4_00, MAX_SELL_YIELD);

        _buy(_offer(false, TICK_98, 1e18), 1e18, _proxyBalance());

        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        Offer memory offer = _offer(false, TICK_98, 1e18);

        vm.expectRevert("MidnightLib/buy-yield-too-low");
        _buy(offer, 1e18, type(uint256).max);
    }

    // A maxBuyTick under the fee leaves nothing fillable, because even a free offer costs the fee.
    function test_buyMidnight_maxBuyTickBelowFee() public {
        _setFees(5, 0.0025e18, 0);

        assertLt(MidnightTickLib.tickToPrice(TICK_SPACING), _settlementFee());

        _setConfig(TICK_SPACING, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/buy-price-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        vm.expectRevert("MidnightLib/buy-price-too-high");
        _buy(_offer(false, 0, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_offerReceiverIsProxy() public {
        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.receiverIfMakerIsSeller = address(almProxy);

        vm.expectRevert("MidnightLib/invalid-offer-receiver");
        _buy(offer, 1e18, 1e18);

        _setFees(5, 0.0025e18, 0);

        uint256 units    = 1_234.567e18;
        uint256 expected = _buyerAssets(units, TICK_98);
        uint256 toMaker  = _makerSellerAssets(units, TICK_98);

        assertGt(expected - toMaker, 0);

        address receiver = makeAddr("receiver");

        offer = _offer(false, TICK_98, uint128(units));
        offer.receiverIfMakerIsSeller = receiver;

        uint256 feeBefore = loanToken.balanceOf(MIDNIGHT);

        assertEq(_buy(offer, units, expected),            expected);
        assertEq(loanToken.balanceOf(receiver),           toMaker);
        assertEq(loanToken.balanceOf(MIDNIGHT) - feeBefore, expected - toMaker);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),  5_000_000e18 - expected);
    }

    function test_buyMidnight_marketNotTouched() public {
        Market memory untouched = market;
        untouched.maturity = market.maturity + 1 days;

        bytes32 untouchedId = MidnightIdLib.toId(untouched);

        vm.prank(GROVE_EXECUTOR);
        vm.expectRevert(abi.encodeWithSignature("MarketNotCreated()"));
        foreignController.setMidnightMarketConfig(
            untouched, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 0
        );

        Offer memory offer = _offer(false, TICK_98, 1e18);
        offer.market = untouched;

        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/buy-not-enabled");
        foreignController.buyMidnight(untouchedId, offer, new bytes(0), 1e18, 1e18);

        assertEq(harness.touchMarket(untouched), untouchedId);

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightMarketConfig(
            untouched, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 0
        );

        vm.prank(maker);
        harness.supplyCollateral(untouched, 0, 1_000_000e18, maker);

        bytes32 untouchedBuyKey =
            RateLimitHelpers.makeBytes32Key(MidnightLib.LIMIT_MIDNIGHT_BUY, untouchedId);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(untouchedBuyKey, 5_000_000e18, 0);

        vm.prank(ALM_RELAYER);
        assertEq(
            foreignController.buyMidnight(untouchedId, offer, new bytes(0), 1e18, 1e18),
            _buyerAssets(1e18, TICK_98)
        );
    }

    function test_buyMidnight_continuousFeeTooHigh() public {
        _setFees(0, 0, 1);

        _setConfig(TICK_99, TICK_98, 0);

        vm.expectRevert("MidnightLib/continuous-fee-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        _setConfig(TICK_99, TICK_98, 1);

        assertEq(_buy(_offer(false, TICK_98, 1e18), 1e18, 1e18), _buyerAssets(1e18, TICK_98));
    }

    function test_buyMidnight_maxAssetsInTooLow() public {
        uint256 units       = 1_000e18;
        uint256 maxAssetsIn = _buyerAssets(units, TICK_98) - 1;

        Offer memory offer = _offer(false, TICK_98, uint128(units));

        vm.expectRevert(stdError.arithmeticError);
        _buy(offer, units, maxAssetsIn);
    }

    function test_buyMidnight_ratifierFailed() public {
        Offer memory offer = _offer(false, TICK_98, 1e18, bytes32(0), address(new FailingRatifier()));

        vm.prank(maker);
        harness.setIsAuthorized(offer.ratifier, true, maker);

        vm.expectRevert(abi.encodeWithSignature("RatifierFailed()"));
        _buy(offer, 1e18, 1e18);
    }

    function test_buyMidnight_zeroMaxAmount() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, 0, 0);

        vm.expectRevert("RateLimits/zero-maxAmount");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);
    }

    function test_buyMidnight_rateLimitBoundary() public {
        uint256 units          = 1_000e18;
        uint256 expectedAssets = _buyerAssets(units, TICK_98);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, expectedAssets - 1, 0);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        _buy(_offer(false, TICK_98, uint128(units)), units, expectedAssets);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, expectedAssets, 0);

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, expectedAssets), expectedAssets);

        assertEq(rateLimits.getCurrentRateLimit(buyKey), 0);
    }

    // Mocked because every take is capped at the proxy's credit, so Midnight cannot report debt.
    function test_buyMidnight_debtReported() public {
        uint256 units = 1_000e18;

        uint256 maxAssetsIn = _buyerAssets(units, TICK_98);

        _mockDebt();

        vm.expectRevert("MidnightLib/debt-not-zero");
        _buy(_offer(false, TICK_98, uint128(units)), units, maxAssetsIn);
    }

}

contract ForeignControllerMidnightBuySuccessTests is MidnightTestBase {

    function test_buyMidnight() public {
        uint256 units          = 1_000_000e18;
        uint256 expectedAssets = _buyerAssets(units, TICK_98);

        assertEq(_credit(),                                    0);
        assertEq(midnight.debt(marketId, address(almProxy)),   0);
        assertEq(loanToken.balanceOf(address(almProxy)),       10_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),       5_000_000e18);

        uint256 assetsSpent = _buy(_offer(false, TICK_98, uint128(units)), units, expectedAssets + 1_000e18);

        assertEq(assetsSpent,                                  expectedAssets);
        assertEq(_credit(),                                    units);
        assertEq(midnight.debt(marketId, address(almProxy)),   0);
        assertEq(loanToken.balanceOf(address(almProxy)),       10_000_000e18 - expectedAssets);
        assertEq(loanToken.balanceOf(address(takeBuffer)),     0);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT), 0);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),       5_000_000e18 - expectedAssets);

        assertLt(expectedAssets, units);
    }

    function test_buyMidnight_sequentialTakes() public {
        uint256 units0 = 600_000e18;
        uint256 units1 = 400_000e18;

        uint256 assets0 = _buyerAssets(units0, TICK_98);
        uint256 assets1 = _buyerAssets(units1, TICK_99);

        assertEq(
            _buy(_offer(false, TICK_98, uint128(units0), "group-0", address(ratifier)), units0, assets0),
            assets0
        );
        assertEq(
            _buy(_offer(false, TICK_99, uint128(units1), "group-1", address(ratifier)), units1, assets1),
            assets1
        );

        assertEq(_credit(),                                        units0 + units1);
        assertEq(loanToken.balanceOf(address(almProxy)),           10_000_000e18 - assets0 - assets1);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT), 0);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),           5_000_000e18 - assets0 - assets1);
    }

}

contract MidnightSellTestBase is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    uint256 buySpend;

    function setUp() public override {
        super.setUp();

        buySpend = _seedCredit(SEEDED_UNITS);
    }

}

contract ForeignControllerMidnightSellFailureTests is MidnightSellTestBase {

    function test_sellMidnight_notRelayer() public {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            RELAYER
        ));
        foreignController.sellMidnight(marketId, _offer(true, TICK_99, 1e18), new bytes(0), 1e18, 1);
    }

    function test_sellMidnight_minAssetsOutNotSet() public {
        vm.expectRevert("MidnightLib/min-assets-out-not-set");
        _sell(_offer(true, TICK_99, 1e18), 1e18, 0);
    }

    function test_sellMidnight_takeBufferNotSet() public {
        _clearTakeBuffer();

        vm.expectRevert("MidnightLib/take-buffer-not-set");
        _sell(_offer(true, TICK_99, 1e18), 1e18, 1);
    }

    function test_sellMidnight_sellNotEnabled() public {
        Market memory otherMarket = market;
        otherMarket.maturity = market.maturity + 1 days;

        Offer memory offer = _offer(true, TICK_99, 1e18);
        offer.market = otherMarket;

        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/sell-not-enabled");
        foreignController.sellMidnight(
            MidnightIdLib.toId(otherMarket), offer, new bytes(0), 1e18, 1
        );
    }

    function test_sellMidnight_invalidMidnight() public {
        Offer memory offer = _offer(true, TICK_99, 1e18);
        offer.market.midnight = makeAddr("otherMidnight");

        vm.expectRevert("MidnightLib/invalid-midnight");
        _sell(offer, 1e18, 1);
    }

    function test_sellMidnight_invalidOfferDirection() public {
        vm.expectRevert("MidnightLib/invalid-offer-direction");
        _sell(_offer(false, TICK_99, 1e18), 1e18, 1);
    }

    function test_sellMidnight_priceTooLow() public {
        _setConfig(TICK_99, TICK_99 + TICK_SPACING, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/sell-price-too-low");
        _sell(_offer(true, TICK_99, 1e18), 1e18, 1);
    }

    // Selling derives the same bound from the same calldata maturity, so it binds the id too.
    function test_sellMidnight_marketMismatchBeyondFeeHorizon() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        Offer memory offer = _offer(true, TICK_99, 1e18);
        offer.market.maturity = block.timestamp + 1e18 / MidnightLib.MAX_CONTINUOUS_FEE + 1;

        vm.expectRevert("MidnightLib/market-mismatch");
        _sell(offer, 1e18, 1);
    }

    function test_sellMidnight_sellYieldTooHighBoundary() public {
        _setFees(5, 0.0025e18, 0);
        _setYields(MIN_BUY_YIELD, 2_00);

        uint256 bound = MidnightLib._minSellPrice(2_00, _timeToMaturity(), 1e18, 0) + _settlementFee();

        uint16 tick = TICK_98;
        while (MidnightTickLib.tickToPrice(tick) < bound) tick += TICK_SPACING;

        Offer memory tooCheap = _offer(true, tick - TICK_SPACING, 1e18);

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(tooCheap, 1e18, 1);

        assertEq(_sell(_offer(true, tick, 1e18), 1e18, 1), _sellerAssets(1e18, tick));
    }

    function test_sellMidnight_priceBoundIncludesSettlementFee() public {
        _setFees(5, 0.0025e18, 0);

        assertGt(_settlementFee(), 0);

        uint256 netPrice = MidnightTickLib.tickToPrice(TICK_99) - _settlementFee();

        uint16 boundTick = TICK_99;
        while (MidnightTickLib.tickToPrice(boundTick) > netPrice) boundTick--;

        assertLt(boundTick, TICK_99);

        _setConfig(TICK_99, boundTick + 1, MAX_CONTINUOUS_FEE_CBP);

        vm.expectRevert("MidnightLib/sell-price-too-low");
        _sell(_offer(true, TICK_99, 1e18), 1e18, 1);

        _setConfig(TICK_99, boundTick, MAX_CONTINUOUS_FEE_CBP);

        assertEq(_sell(_offer(true, TICK_99, 1e18), 1e18, 1), _sellerAssets(1e18, TICK_99));
    }

    function test_sellMidnight_minAssetsOutNotMet() public {
        uint256 units        = 1_000e18;
        uint256 minAssetsOut = _sellerAssets(units, TICK_99) + 1;

        Offer memory offer = _offer(true, TICK_99, uint128(units));

        vm.expectRevert("MidnightLib/min-assets-out-not-met");
        _sell(offer, units, minAssetsOut);
    }

    function test_sellMidnight_zeroMaxAmount() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(sellKey, 0, 0);

        vm.expectRevert("RateLimits/zero-maxAmount");
        _sell(_offer(true, TICK_99, 1e18), 1e18, 1);
    }

    function test_sellMidnight_rateLimitBoundary() public {
        uint256 units    = 1_000e18;
        uint256 expected = _sellerAssets(units, TICK_99);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(sellKey, expected - 1, 0);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        _sell(_offer(true, TICK_99, uint128(units)), units, 1);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(sellKey, expected, 0);

        assertEq(_sell(_offer(true, TICK_99, uint128(units)), units, 1), expected);

        assertEq(rateLimits.getCurrentRateLimit(sellKey), 0);
    }

    function test_sellMidnight_assetsBasedOfferNotTrimmed() public {
        uint256 fullAssets = _sellerAssets(SEEDED_UNITS, TICK_99);

        Offer memory offer = _offer(true, TICK_99, uint128(SEEDED_UNITS));

        offer.maxUnits  = 0;
        offer.maxAssets = uint128(fullAssets / 2);

        vm.expectRevert(abi.encodeWithSignature("ConsumedAssets()"));
        _sell(offer, SEEDED_UNITS, 1);

        assertEq(_sell(offer, SEEDED_UNITS / 2, 1), fullAssets / 2);
    }

    function test_sellMidnight_debtReported() public {
        _mockDebt();

        vm.expectRevert("MidnightLib/debt-not-zero");
        _sell(_offer(true, TICK_99, uint128(SEEDED_UNITS)), SEEDED_UNITS, 1);
    }

}

contract ForeignControllerMidnightSellSuccessTests is MidnightSellTestBase {

    function test_sellMidnight() public {
        uint256 units    = 400_000e18;
        uint256 expected = _sellerAssets(units, TICK_99);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_credit(),                              SEEDED_UNITS);
        assertEq(rateLimits.getCurrentRateLimit(buyKey), 5_000_000e18 - buySpend);

        uint256 assetsReceived = _sell(_offer(true, TICK_99, uint128(units)), units, expected);

        assertEq(assetsReceived,                             expected);
        assertEq(_credit(),                                  SEEDED_UNITS - units);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)),     balanceBefore + expected);
        assertEq(loanToken.balanceOf(address(takeBuffer)),   0);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),    5_000_000e18 - expected);

        assertEq(rateLimits.getCurrentRateLimit(buyKey), 5_000_000e18 - buySpend);
    }

    function test_sellMidnight_unitsExceedCredit() public {
        uint256 expected = _sellerAssets(SEEDED_UNITS, TICK_99);

        assertEq(
            _sell(_offer(true, TICK_99, uint128(SEEDED_UNITS * 2)), SEEDED_UNITS + 1, expected),
            expected
        );

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    function test_sellMidnight_noCreditToSell() public {
        uint256 expected = _sellerAssets(SEEDED_UNITS, TICK_99);

        _sell(_offer(true, TICK_99, uint128(SEEDED_UNITS)), SEEDED_UNITS, expected);

        assertEq(_credit(), 0);

        vm.expectRevert("MidnightLib/no-credit-to-sell");
        _sell(
            _offer(true, TICK_99, uint128(SEEDED_UNITS), "group-1", address(ratifier)),
            SEEDED_UNITS,
            1
        );
    }

    function test_sellMidnight_creditDecaysWithContinuousFee() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        // Bought with the fee live, so this tranche carries a pending fee the seeded one does not.
        _seedCredit(SEEDED_UNITS);

        uint256 held = 2 * SEEDED_UNITS;

        assertEq(_credit(), held);

        vm.warp(block.timestamp + _timeToMaturity() / 2);

        uint256 decayed = _credit();

        assertLt(decayed, held);

        assertLt(_sell(_offer(true, MAX_TICK, uint128(held)), decayed, 1), held);

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    function test_sellMidnight_sequentialTakes() public {
        uint256 units0 = 600_000e18;
        uint256 units1 = SEEDED_UNITS - units0;

        uint256 assets0 = _sellerAssets(units0, TICK_99);
        uint256 assets1 = _sellerAssets(units1, TICK_99 + TICK_SPACING);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(
            _sell(_offer(true, TICK_99, uint128(units0), "group-0", address(ratifier)), units0, assets0),
            assets0
        );
        assertEq(
            _sell(
                _offer(true, TICK_99 + TICK_SPACING, uint128(units1), "group-1", address(ratifier)),
                units1,
                assets1
            ),
            assets1
        );

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)),     balanceBefore + assets0 + assets1);
        assertEq(harness.consumed(maker, "group-0"),         units0);
        assertEq(harness.consumed(maker, "group-1"),         units1);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),    5_000_000e18 - assets0 - assets1);
    }

    function test_sellMidnight_unitsExceedRemainingCredit() public {
        uint256 units0 = 600_000e18;

        uint256 assets0 = _sellerAssets(units0, TICK_99);

        assertEq(
            _sell(_offer(true, TICK_99, uint128(units0), "group-0", address(ratifier)), units0, assets0),
            assets0
        );

        assertEq(_credit(), SEEDED_UNITS - units0);

        uint256 assets1 = _sellerAssets(SEEDED_UNITS - units0, TICK_99);

        assertEq(
            _sell(
                _offer(true, TICK_99, uint128(SEEDED_UNITS), "group-1", address(ratifier)),
                SEEDED_UNITS,
                assets1
            ),
            assets1
        );

        assertEq(_credit(), 0);
    }

    function test_sellMidnight_worksWhenBuysAreBlocked() public {
        _setFees(0, 0, 1);
        _setConfig(0, TICK_98, 0);

        uint256 units    = 400_000e18;
        uint256 expected = _sellerAssets(units, TICK_99);

        vm.expectRevert("MidnightLib/buy-not-enabled");
        _buy(_offer(false, TICK_98, uint128(units)), units, type(uint256).max);

        assertEq(_sell(_offer(true, TICK_99, uint128(units)), units, expected), expected);
    }

    function test_sellMidnight_buyLimitNotConfigured() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, 0, 0);

        uint256 units    = 400_000e18;
        uint256 expected = _sellerAssets(units, TICK_99);

        assertEq(_sell(_offer(true, TICK_99, uint128(units)), units, expected), expected);

        assertEq(rateLimits.getCurrentRateLimit(buyKey), 0);
    }

}

contract ForeignControllerMidnightSellFloorFeeTests is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    uint16 constant SELL_YIELD = 2_00;

    function test_sellMidnight_yieldFloorIgnoresLaterFeeIncrease() public {
        _setYields(MIN_BUY_YIELD, SELL_YIELD);
        _seedCredit(SEEDED_UNITS);

        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        uint256 fee = _settlementFee();
        uint256 ttm = _timeToMaturity();

        uint256 positionFloor = MidnightLib._minSellPrice(SELL_YIELD, ttm, 1e18, 0) + fee;
        uint256 marketFloor   =
            MidnightLib._minSellPrice(SELL_YIELD, ttm, 1e18, MidnightLib.MAX_CONTINUOUS_FEE * ttm) + fee;

        uint16 tick = TICK_99;
        while (MidnightTickLib.tickToPrice(tick) >= positionFloor) tick -= TICK_SPACING;

        assertGe(MidnightTickLib.tickToPrice(tick), marketFloor);
        assertGe(MidnightTickLib.tickToPrice(tick), MidnightTickLib.tickToPrice(TICK_98) + fee);

        uint256 units = SEEDED_UNITS / 2;

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(_offer(true, tick, uint128(units)), units, 1);
    }

    function test_sellMidnight_yieldFloorIgnoresLaterFeeDecrease() public {
        _setYields(MIN_BUY_YIELD, SELL_YIELD);
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);

        harness.setMarketContinuousFee(marketId, 0);

        uint256 fee = _settlementFee();
        uint256 ttm = _timeToMaturity();

        uint256 positionFloor =
            MidnightLib._minSellPrice(SELL_YIELD, ttm, 1e18, MidnightLib.MAX_CONTINUOUS_FEE * ttm) + fee;
        uint256 marketFloor   = MidnightLib._minSellPrice(SELL_YIELD, ttm, 1e18, 0) + fee;

        uint16 tick = TICK_99;
        while (MidnightTickLib.tickToPrice(tick) >= marketFloor) tick -= TICK_SPACING;

        assertGe(MidnightTickLib.tickToPrice(tick), positionFloor);
        assertGe(MidnightTickLib.tickToPrice(tick), MidnightTickLib.tickToPrice(TICK_98) + fee);

        uint256 units = SEEDED_UNITS / 2;

        assertEq(_sell(_offer(true, tick, uint128(units)), units, 1), _sellerAssets(units, tick));
    }

    function _blendedFloor() internal view returns (uint256) {
        ( uint128 credit, uint128 pendingFee, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        assertEq(uint256(pendingFee) * 1e18 / credit, _capFraction() / 2);

        return MidnightLib._minSellPrice(
            SELL_YIELD, _timeToMaturity(), credit, pendingFee
        ) + _settlementFee();
    }

    function _capFraction() internal view returns (uint256) {
        return MidnightLib.MAX_CONTINUOUS_FEE * _timeToMaturity();
    }

    function test_sellMidnight_trancheFloorBlendsAcrossFeeIncrease() public {
        _setYields(MIN_BUY_YIELD, SELL_YIELD);

        _seedCredit(SEEDED_UNITS);
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);

        uint256 blendedFloor = _blendedFloor();
        uint256 marketFloor  =
            MidnightLib._minSellPrice(SELL_YIELD, _timeToMaturity(), 1e18, MidnightLib.MAX_CONTINUOUS_FEE * _timeToMaturity())
            + _settlementFee();

        assertLt(marketFloor, blendedFloor);

        uint16 tick = TICK_99;
        while (MidnightTickLib.tickToPrice(tick) >= blendedFloor) tick -= TICK_SPACING;

        assertGe(MidnightTickLib.tickToPrice(tick), marketFloor);
        assertGe(MidnightTickLib.tickToPrice(tick), MidnightTickLib.tickToPrice(TICK_98) + _settlementFee());

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(_offer(true, tick, uint128(SEEDED_UNITS)), SEEDED_UNITS, 1);
    }

    function test_sellMidnight_trancheFloorBlendsAcrossFeeDecrease() public {
        _setYields(MIN_BUY_YIELD, SELL_YIELD);

        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);
        harness.setMarketContinuousFee(marketId, 0);
        _seedCredit(SEEDED_UNITS);

        uint256 blendedFloor = _blendedFloor();
        uint256 marketFloor  =
            MidnightLib._minSellPrice(SELL_YIELD, _timeToMaturity(), 1e18, 0) + _settlementFee();

        assertLt(blendedFloor, marketFloor);

        uint16 tick = TICK_99;
        while (MidnightTickLib.tickToPrice(tick) >= marketFloor) tick -= TICK_SPACING;

        assertGe(MidnightTickLib.tickToPrice(tick), blendedFloor);
        assertGe(MidnightTickLib.tickToPrice(tick), MidnightTickLib.tickToPrice(TICK_98) + _settlementFee());

        assertEq(
            _sell(_offer(true, tick, uint128(SEEDED_UNITS)), SEEDED_UNITS, 1),
            _sellerAssets(SEEDED_UNITS, tick)
        );
    }

    // Upstream accrues the whole lien by maturity, which is what collapses the floor onto par.
    function test_sellMidnight_postMaturityLienIsFullyAccrued() public {
        _setYields(MIN_BUY_YIELD, SELL_YIELD);
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);

        ( , uint128 pendingFeeBefore, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        assertGt(pendingFeeBefore, 0);

        vm.warp(market.maturity + 1);

        ( uint128 credit, uint128 pendingFee, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        assertEq(pendingFee, 0);
        assertEq(_settlementFee(), 0);
        assertEq(
            MidnightLib._minSellPrice(SELL_YIELD, _timeToMaturity(), credit, pendingFee),
            1e18
        );

        assertGe(MidnightTickLib.tickToPrice(TICK_99), MidnightTickLib.tickToPrice(TICK_98));

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(_offer(true, TICK_99, uint128(credit)), credit, 1);
    }

}

contract ForeignControllerMidnightMarketConfigTests is MidnightTestBase {

    function test_setMidnightMarketConfig_marketNotCreated() public {
        Market memory unknown = market;
        unknown.maturity = market.maturity + 1 days;

        vm.prank(GROVE_EXECUTOR);
        vm.expectRevert(abi.encodeWithSignature("MarketNotCreated()"));
        foreignController.setMidnightMarketConfig(
            unknown, TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBP, 0, 1
        );

        assertEq(foreignController.midnightMarketConfigs(MidnightIdLib.toId(unknown)).minSellTick, 0);
    }

    function test_setMidnightMarketConfig_cachesTheVenueMarket() public view {
        MidnightLib.MarketConfig memory config = foreignController.midnightMarketConfigs(marketId);

        assertEq(config.maxBuyTick,       TICK_99);
        assertEq(config.minSellTick,      TICK_98);
        assertEq(config.maxMakeOfferSize, 0);
        assertEq(config.maturity,         midnight.toMarket(marketId).maturity);
        assertEq(config.loanToken,        midnight.toMarket(marketId).loanToken);
    }

}

contract MidnightRedeemTestBase is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        _seedCredit(SEEDED_UNITS);
    }

}

contract ForeignControllerMidnightRedeemFailureTests is MidnightRedeemTestBase {

    function test_redeemMidnight_notRelayer() public {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            RELAYER
        ));
        foreignController.redeemMidnight(marketId, 1e18, 0);
    }

    function test_redeemMidnight_zeroMinAssetsOut() public {
        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/min-assets-out-not-set");
        foreignController.redeemMidnight(marketId, 1e18, 0);
    }

    function test_redeemMidnight_takeBufferNotSet() public {
        _repay(SEEDED_UNITS);

        _clearTakeBuffer();

        vm.expectRevert("MidnightLib/take-buffer-not-set");
        _redeem(SEEDED_UNITS, 1);
    }

    function test_redeemMidnight_zeroUnits() public {
        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/zero-units");
        foreignController.redeemMidnight(marketId, 1e18, 1);
    }

    function test_redeemMidnight_minAssetsOutNotMet() public {
        _repay(100_000e18);

        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/min-assets-out-not-met");
        foreignController.redeemMidnight(marketId, SEEDED_UNITS, 100_000e18 + 1);

        assertEq(_redeem(SEEDED_UNITS, 100_000e18), 100_000e18);
    }

    function test_redeemMidnight_zeroMaxAmount() public {
        _repay(SEEDED_UNITS);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(redeemKey, 0, 0);

        vm.prank(ALM_RELAYER);
        vm.expectRevert("RateLimits/zero-maxAmount");
        foreignController.redeemMidnight(marketId, 1e18, 1);
    }

    function test_redeemMidnight_rateLimitBoundary() public {
        _repay(SEEDED_UNITS);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(redeemKey, 1_000e18 - 1, 0);

        vm.prank(ALM_RELAYER);
        vm.expectRevert("RateLimits/rate-limit-exceeded");
        foreignController.redeemMidnight(marketId, 1_000e18, 1);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(redeemKey, 1_000e18, 0);

        assertEq(_redeem(1_000e18, 1_000e18), 1_000e18);
    }

    function test_redeemMidnight_marketNotOnboarded() public {
        Market memory otherMarket = market;
        otherMarket.maturity = market.maturity + 1 days;

        vm.prank(ALM_RELAYER);
        vm.expectRevert("MidnightLib/market-not-onboarded");
        foreignController.redeemMidnight(MidnightIdLib.toId(otherMarket), 1e18, 0);
    }

    function test_redeemMidnight_debtReported() public {
        _repay(SEEDED_UNITS);

        _mockDebt();

        vm.expectRevert("MidnightLib/debt-not-zero");
        _redeem(SEEDED_UNITS, 1);
    }

    function test_redeemMidnight_invalidMidnight() public {
        _repay(SEEDED_UNITS);

        Market memory otherMarket = market;
        otherMarket.midnight = makeAddr("otherMidnight");

        vm.mockCall(MIDNIGHT, abi.encodeCall(IMidnight.toMarket, (marketId)), abi.encode(otherMarket));

        vm.expectRevert("MidnightLib/invalid-midnight");
        _redeem(SEEDED_UNITS, 1);
    }

    function test_redeemMidnight_marketMismatch() public {
        _repay(SEEDED_UNITS);

        Market memory otherMarket = market;
        otherMarket.maturity = market.maturity + 1 days;

        assertNotEq(MidnightIdLib.toId(otherMarket), marketId);

        vm.mockCall(MIDNIGHT, abi.encodeCall(IMidnight.toMarket, (marketId)), abi.encode(otherMarket));

        vm.expectRevert("MidnightLib/market-mismatch");
        _redeem(SEEDED_UNITS, 1);
    }

}

contract ForeignControllerMidnightRedeemSuccessTests is MidnightRedeemTestBase {

    function test_redeemMidnight() public {
        _repay(SEEDED_UNITS);

        uint256 units         = 400_000e18;
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));
        uint256 buyLimit      = rateLimits.getCurrentRateLimit(buyKey);

        uint256 assetsWithdrawn = _redeem(units, units);

        assertEq(assetsWithdrawn,                            units);
        assertEq(_credit(),                                  SEEDED_UNITS - units);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)),      balanceBefore + units);
        assertEq(loanToken.balanceOf(address(takeBuffer)),    0);
        assertEq(rateLimits.getCurrentRateLimit(redeemKey),   5_000_000e18 - units);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),      buyLimit);
    }

    function test_redeemMidnight_bufferDonationBeforeRedeemSwept() public {
        _repay(SEEDED_UNITS);

        uint256 units    = 400_000e18;
        uint256 donation = 1_000e18;

        loanToken.mint(address(takeBuffer), donation);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        vm.expectRevert("MidnightLib/min-assets-out-not-met");
        _redeem(units, units + 1);

        assertEq(_redeem(units, units), units);

        assertEq(loanToken.balanceOf(address(almProxy)),    balanceBefore + units + donation);
        assertEq(loanToken.balanceOf(address(takeBuffer)),  0);
        assertEq(rateLimits.getCurrentRateLimit(redeemKey), 5_000_000e18 - units);
    }

    function test_redeemMidnight_clampsUnitsToWithdrawable() public {
        _repay(100_000e18);

        assertEq(midnight.withdrawable(marketId), 100_000e18);

        uint256 assetsWithdrawn = _redeem(SEEDED_UNITS, 1);

        assertEq(assetsWithdrawn,                 100_000e18);
        assertEq(_credit(),                       SEEDED_UNITS - 100_000e18);
        assertEq(midnight.withdrawable(marketId), 0);
    }

    function test_redeemMidnight_clampsUnitsToCredit() public {
        _repay(SEEDED_UNITS);

        uint256 assetsWithdrawn = _redeem(SEEDED_UNITS * 2, SEEDED_UNITS);

        assertEq(assetsWithdrawn, SEEDED_UNITS);
        assertEq(_credit(),       0);
    }

}

contract ForeignControllerMidnightDrainingTokenTests is MidnightTestBase {

    function _newLoanToken() internal override returns (MockERC20) {
        return new DrainingLoanToken(_loanTokenDecimals());
    }

    function test_buyMidnight_maxAssetsInExceeded() public {
        uint256 units = 1_000e18;
        uint256 cost  = _buyerAssets(units, TICK_98);

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, cost), cost);

        DrainingLoanToken(address(loanToken)).setDrain(address(takeBuffer), 1);

        loanToken.mint(address(takeBuffer), cost);

        vm.expectRevert("MidnightLib/max-assets-in-exceeded");
        _buy(_offer(false, TICK_98, uint128(units)), units, cost);
    }

}

contract ForeignControllerMidnightSlashingTests is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    address liquidator = makeAddr("liquidator");

    function setUp() public override {
        super.setUp();

        _seedCredit(SEEDED_UNITS);
    }

    function _slash() internal {
        oracle.setPrice(1e36 / 100);

        vm.prank(liquidator);
        harness.liquidate(market, 0, 0, 0, maker, false, liquidator, address(0), "");

        assertGt(midnight.lossFactor(marketId), 0);
    }

    function _postSlashCredit(uint256 credit) internal view returns (uint256) {
        return credit * (type(uint128).max - midnight.lossFactor(marketId)) / type(uint128).max;
    }

    function test_buyMidnight_lossFactorTooHigh() public {
        _slash();

        oracle.setPrice(1e36);

        uint128 lossFactor = midnight.lossFactor(marketId);

        vm.expectRevert("MidnightLib/loss-factor-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        _setConfig(TICK_99, TICK_98, MAX_CONTINUOUS_FEE_CBP, lossFactor - 1);

        vm.expectRevert("MidnightLib/loss-factor-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        _setConfig(TICK_99, TICK_98, MAX_CONTINUOUS_FEE_CBP, lossFactor);

        assertEq(_buy(_offer(false, TICK_98, 1e18), 1e18, 1e18), _buyerAssets(1e18, TICK_98));
    }

    function test_sellMidnight_afterSlashing() public {
        uint256 creditBefore = _credit();

        _slash();

        uint256 slashedCredit = _postSlashCredit(creditBefore);

        assertLt(slashedCredit, creditBefore);
        assertEq(_credit(),     slashedCredit);

        uint256 expected = _sellerAssets(slashedCredit, TICK_99);

        assertEq(
            _sell(_offer(true, TICK_99, uint128(SEEDED_UNITS)), slashedCredit, expected),
            expected
        );

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    // Slashing scales the lien with the credit, which is what keeps the sell floor under par.
    function test_sellMidnight_slashingPreservesLienPerUnit() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);

        ( uint128 creditBefore, uint128 pendingFeeBefore, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        assertGt(pendingFeeBefore, 0);

        uint256 ratioBefore = uint256(pendingFeeBefore) * 1e18 / creditBefore;

        _slash();

        ( uint128 creditAfter, uint128 pendingFeeAfter, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        assertLt(creditAfter, creditBefore);

        uint256 ratioAfter = uint256(pendingFeeAfter) * 1e18 / creditAfter;

        assertApproxEqAbs(ratioAfter, ratioBefore, 1);
        assertLe(ratioAfter, ratioBefore);
        assertLe(ratioAfter, 1e18);
    }

    function test_redeemMidnight_afterSlashing() public {
        _slash();

        uint256 slashedCredit = _credit();

        _repay(slashedCredit);

        assertEq(_redeem(SEEDED_UNITS, slashedCredit), slashedCredit);

        assertEq(_credit(), 0);
    }

    function test_midnightExits_workWhenEntryIsGatedOnLossFactor() public {
        _slash();
        oracle.setPrice(1e36);

        uint256 slashedCredit = _credit();

        vm.expectRevert("MidnightLib/loss-factor-too-high");
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);

        uint256 sold = slashedCredit / 2;

        assertEq(
            _sell(_offer(true, TICK_99, uint128(sold)), sold, _sellerAssets(sold, TICK_99)),
            _sellerAssets(sold, TICK_99)
        );

        _repay(slashedCredit - sold);

        assertEq(_redeem(slashedCredit - sold, slashedCredit - sold), slashedCredit - sold);
    }

}

contract ForeignControllerMidnightMaturityTests is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        _seedCredit(SEEDED_UNITS);

        vm.warp(market.maturity + 1);
    }

    function test_buyMidnight_postMaturity() public {
        vm.expectRevert(abi.encodeWithSignature("CannotIncreaseDebtPostMaturity()"));
        _buy(_offer(false, TICK_98, 1e18), 1e18, 1e18);
    }

    // Upstream blocks the seller's debt increasing rather than maturity itself, so a maker holding
    // credit can still be bought from.
    function test_buyMidnight_postMaturityMakerHoldsCredit() public {
        // Back to the start of the term, where a near-par sale still clears the yield rail.
        vm.warp(market.maturity - MATURITY_PERIOD);

        _repay(SEEDED_UNITS);
        _sell(_offer(true, TICK_99, uint128(SEEDED_UNITS)), SEEDED_UNITS, 1);

        vm.warp(market.maturity + 1);

        uint256 creditBefore = _credit();

        _buy(_offer(false, TICK_98, uint128(SEEDED_UNITS)), SEEDED_UNITS, _proxyBalance());

        assertEq(_credit(), creditBefore + SEEDED_UNITS);
    }

    // With no term left, any discount is unbounded yield against a redemption that pays par, so
    // exiting after maturity only clears at par.
    function test_sellMidnight_postMaturity() public {
        uint256 units = 400_000e18;

        Offer memory discounted = _offer(true, TICK_99, uint128(units));

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(discounted, units, 1);

        uint256 expected = _sellerAssets(units, MAX_TICK);

        assertEq(_sell(_offer(true, MAX_TICK, uint128(units)), units, expected), expected);

        assertEq(_credit(),                               SEEDED_UNITS - units);
        assertEq(rateLimits.getCurrentRateLimit(sellKey), 5_000_000e18 - expected);
    }

    function test_redeemMidnight_postMaturity() public {
        _repay(SEEDED_UNITS);

        assertEq(_redeem(SEEDED_UNITS, SEEDED_UNITS), SEEDED_UNITS);

        assertEq(_credit(), 0);
    }

    // The floor is par after maturity, so a live zero day fee puts even a par offer out of reach of a
    // taker sell, and redemption is the only taker exit left. A maker sell at par still fills, because
    // the taker pays the fee.
    function test_sellMidnight_postMaturityPricesAtTheFloorFee() public {
        _setFees(0, 0.000014e18, 0);  // the protocol's own cap for the zero day slot
        _setFees(5, 0.0025e18,   0);

        assertEq(_settlementFee(), 0.000014e18);
        assertEq(_settlementFee(), midnight.settlementFee(marketId, 0));

        uint256 units = 400_000e18;

        Offer memory atPar = _offer(true, MAX_TICK, uint128(units));

        vm.expectRevert("MidnightLib/sell-yield-too-high");
        _sell(atPar, units, 1);

        _repay(units);

        assertEq(_redeem(units, units), units);
    }

}

// Maker callback that tries to make the proxy a party or a payer; failures are swallowed so the end state can be asserted.
contract HostileCallback {

    bytes32 constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;

    bool public tookOffer;
    bool public withdrew;
    bool public authorized;
    bool public repaid;

    uint256 public allowanceSeen;  // the proxy's live approval at the time of the callback

    address public controller;
    address public reentryDestination;

    bool  public reenteredController;
    bytes public reentryRevertData;

    constructor(address midnight_) {
        midnight = midnight_;
    }

    function approveMidnight(address token) external {
        IERC20(token).approve(midnight, type(uint256).max);
    }

    function setControllerReentry(address controller_, address destination_) external {
        controller         = controller_;
        reentryDestination = destination_;
    }

    function onBuy(bytes32, Market memory market, uint256, uint256, uint256, address, bytes memory data)
        external returns (bytes32)
    {
        ( , , uint256 units) = abi.decode(data, (address, Offer, uint256));

        _reenterController(market.loanToken, units);

        return CALLBACK_SUCCESS;
    }

    function _reenterController(address loanToken, uint256 units) internal {
        if (controller == address(0)) return;

        (bool ok, bytes memory ret) = controller.call(
            abi.encodeWithSignature(
                "transferAsset(address,address,uint256)", loanToken, reentryDestination, units
            )
        );

        reenteredController = ok;
        reentryRevertData   = ret;
    }

    function onSell(
        bytes32,
        Market  memory market,
        uint256,
        uint256,
        uint256,
        address,
        address,
        bytes   memory data
    )
        external returns (bytes32)
    {
        (address proxy, Offer memory attackOffer, uint256 units) =
            abi.decode(data, (address, Offer, uint256));

        allowanceSeen = IERC20(market.loanToken).allowance(proxy, midnight);

        try IMidnight(midnight).take(attackOffer, "", units, address(this), address(0), address(0), "") {
            tookOffer = true;
        } catch {}

        try IMidnight(midnight).withdraw(market, units, proxy, address(this)) {
            withdrew = true;
        } catch {}

        try IMidnightTestHarness(midnight).setIsAuthorized(address(this), true, proxy) {
            authorized = true;
        } catch {}

        try IMidnightTestHarness(midnight).repay(market, 0, address(this), proxy, "") {
            repaid = true;
        } catch {}

        _reenterController(market.loanToken, units);

        return CALLBACK_SUCCESS;
    }

}

contract DonatingCallback {

    bytes32 constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable recipient;

    uint256 public donation;

    constructor(address midnight_, address recipient_) {
        midnight  = midnight_;
        recipient = recipient_;
    }

    function approveMidnight(address token) external {
        IERC20(token).approve(midnight, type(uint256).max);
    }

    function setDonation(uint256 donation_) external {
        donation = donation_;
    }

    function onBuy(bytes32, Market memory market, uint256, uint256, uint256, address, bytes memory)
        external returns (bytes32)
    {
        IERC20(market.loanToken).transfer(recipient, donation);

        return CALLBACK_SUCCESS;
    }

    function onSell(
        bytes32,
        Market  memory market,
        uint256,
        uint256,
        uint256,
        address,
        address,
        bytes   memory
    )
        external returns (bytes32)
    {
        IERC20(market.loanToken).transfer(recipient, donation);

        return CALLBACK_SUCCESS;
    }

}

contract ForeignControllerMidnightCallbackTests is MidnightTestBase {

    HostileCallback hostile;

    function setUp() public override {
        super.setUp();

        hostile = new HostileCallback(MIDNIGHT);

        loanToken.mint(address(hostile), 10_000_000e18);
        hostile.approveMidnight(address(loanToken));
    }

    function _attackOffer(uint256 units) internal view returns (Offer memory offer) {
        offer = Offer({
            market                  : market,
            buy                     : true,
            maker                   : address(almProxy),
            start                   : 0,
            expiry                  : block.timestamp + 1 days,
            tick                    : TICK_98,
            group                   : "attack",
            callback                : address(0),
            callbackData            : new bytes(0),
            receiverIfMakerIsSeller : address(0),
            ratifier                : address(ratifier),
            reduceOnly              : false,
            maxUnits                : uint128(units),
            maxAssets               : 0,
            continuousFeeCap        : type(uint256).max
        });
    }

    function _donor(address recipient, uint256 donation) internal returns (DonatingCallback donor) {
        donor = new DonatingCallback(MIDNIGHT, recipient);

        loanToken.mint(address(donor), 10_000_000e18);

        donor.approveMidnight(address(loanToken));
        donor.setDonation(donation);
    }

    function test_buyMidnight_proxyInflowDuringTakeNotCounted() public {
        uint256 units    = 1_000e18;
        uint256 donation = 1_000e18;

        Offer memory offer = _offer(false, TICK_98, uint128(units));
        offer.callback     = address(_donor(address(almProxy), donation));

        uint256 expected      = _buyerAssets(units, TICK_98);
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_buy(offer, units, expected), expected);

        assertEq(loanToken.balanceOf(address(almProxy)),   balanceBefore - expected + donation);
        assertEq(loanToken.balanceOf(address(takeBuffer)), 0);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),   5_000_000 * loanUnit - expected);
    }

    function test_sellMidnight_proxyInflowDuringTakeNotCounted() public {
        uint256 units    = 1_000e18;
        uint256 donation = 1_000e18;

        _seedCredit(units);

        Offer memory offer = _offer(true, TICK_98, uint128(units));
        offer.callback     = address(_donor(address(almProxy), donation));

        uint256 expected      = _sellerAssets(units, TICK_98);
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        vm.expectRevert("MidnightLib/min-assets-out-not-met");
        _sell(offer, units, expected + 1);

        assertEq(_sell(offer, units, expected), expected);

        assertEq(loanToken.balanceOf(address(almProxy)),   balanceBefore + expected + donation);
        assertEq(loanToken.balanceOf(address(takeBuffer)), 0);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),  5_000_000 * loanUnit - expected);
    }

    function test_buyMidnight_bufferDonationDuringTakeReverts() public {
        uint256 units = 1_000e18;

        Offer memory offer = _offer(false, TICK_98, uint128(units));
        offer.callback     = address(_donor(address(takeBuffer), 1));

        uint256 expected = _buyerAssets(units, TICK_98);

        vm.expectRevert("MidnightLib/buyer-assets-mismatch");
        _buy(offer, units, expected);
    }

    function test_buyMidnight_bufferBalanceIncreasedDuringTakeReverts() public {
        uint256 units    = 1_000e18;
        uint256 expected = _buyerAssets(units, TICK_98);

        Offer memory offer = _offer(false, TICK_98, uint128(units));
        offer.callback     = address(_donor(address(takeBuffer), expected + 1));

        vm.expectRevert("MidnightLib/buffer-balance-increased");
        _buy(offer, units, expected);
    }

    function test_sellMidnight_bufferDonationDuringTakeReverts() public {
        uint256 units = 1_000e18;

        _seedCredit(units);

        Offer memory offer = _offer(true, TICK_98, uint128(units));
        offer.callback     = address(_donor(address(takeBuffer), 1));

        vm.expectRevert("MidnightLib/seller-assets-mismatch");
        _sell(offer, units, 1);
    }

    function test_buyMidnight_bufferDonationBeforeTakeSwept() public {
        uint256 units    = 1_000e18;
        uint256 donation = 1_000e18;
        uint256 expected = _buyerAssets(units, TICK_98);

        loanToken.mint(address(takeBuffer), donation);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, expected), expected);

        assertEq(loanToken.balanceOf(address(almProxy)),   balanceBefore - expected + donation);
        assertEq(loanToken.balanceOf(address(takeBuffer)), 0);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),   5_000_000 * loanUnit - expected);
    }

    function test_sellMidnight_bufferDonationBeforeTakeSwept() public {
        uint256 units    = 1_000e18;
        uint256 donation = 1_000e18;

        _seedCredit(units);

        uint256 expected = _sellerAssets(units, TICK_98);

        loanToken.mint(address(takeBuffer), donation);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        Offer memory offer = _offer(true, TICK_98, uint128(units));

        vm.expectRevert("MidnightLib/min-assets-out-not-met");
        _sell(offer, units, expected + 1);

        assertEq(_sell(offer, units, expected), expected);

        assertEq(loanToken.balanceOf(address(almProxy)),   balanceBefore + expected + donation);
        assertEq(loanToken.balanceOf(address(takeBuffer)), 0);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),  5_000_000 * loanUnit - expected);
    }

    function test_sellMidnight_bufferPullReturnsFalse() public {
        uint256 units = 1_000e18;

        _seedCredit(units);

        uint256 expected = _sellerAssets(units, TICK_98);

        vm.mockCall(
            address(loanToken),
            abi.encodeCall(IERC20.transferFrom, (address(takeBuffer), address(almProxy), expected)),
            abi.encode(false)
        );

        vm.expectRevert("ERC20Lib/transfer-from-failed");
        _sell(_offer(true, TICK_98, uint128(units)), units, expected);
    }


    function test_buyMidnight_hostileMakerCallbackIsContained() public {
        uint256 units    = 1_000e18;
        uint256 expected = _buyerAssets(units, TICK_98);

        Offer memory offer = _offer(false, TICK_98, uint128(units));
        offer.callback     = address(hostile);
        offer.callbackData = abi.encode(address(almProxy), _attackOffer(units), units);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_buy(offer, units, expected), expected);

        assertEq(hostile.allowanceSeen(), 0);

        assertFalse(hostile.tookOffer());
        assertFalse(hostile.withdrew());
        assertFalse(hostile.authorized());
        assertFalse(hostile.repaid());

        assertEq(loanToken.balanceOf(address(almProxy)),            balanceBefore - expected);
        assertEq(loanToken.balanceOf(address(hostile)),             10_000_000e18);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT),  0);
        assertEq(_credit(),                                        units);
        assertEq(midnight.debt(marketId, address(almProxy)),        0);
        assertFalse(harness.isAuthorized(address(almProxy), address(hostile)));
    }

    function test_buyMidnight_hostileMakerCallbackCannotReenterController() public {
        address destination = makeAddr("reentry-destination");

        vm.startPrank(GROVE_EXECUTOR);

        rateLimits.setRateLimitData(
            RateLimitHelpers.makeAssetDestinationKey(
                RateLimitIds.LIMIT_ASSET_TRANSFER,
                address(loanToken),
                destination
            ),
            5_000_000 * loanUnit,
            (1_000_000 * loanUnit) / 1 days
        );

        foreignController.grantRole(RELAYER, address(hostile));

        vm.stopPrank();

        hostile.setControllerReentry(address(foreignController), destination);

        uint256 units = 1_000e18;

        Offer memory offer = _offer(false, TICK_98, uint128(units));
        offer.callback     = address(hostile);
        offer.callbackData = abi.encode(address(almProxy), _attackOffer(units), units);

        _buy(offer, units, _proxyBalance());

        assertFalse(hostile.reenteredController());

        assertEq(
            hostile.reentryRevertData(),
            abi.encodeWithSignature("ReentrancyGuardReentrantCall()")
        );

        assertEq(loanToken.balanceOf(destination), 0);
    }

    function _allowReentryTransfer(address destination) internal {
        vm.startPrank(GROVE_EXECUTOR);

        rateLimits.setRateLimitData(
            RateLimitHelpers.makeAssetDestinationKey(
                RateLimitIds.LIMIT_ASSET_TRANSFER,
                address(loanToken),
                destination
            ),
            5_000_000 * loanUnit,
            (1_000_000 * loanUnit) / 1 days
        );

        foreignController.grantRole(RELAYER, address(hostile));

        vm.stopPrank();

        hostile.setControllerReentry(address(foreignController), destination);
    }

    function test_sellMidnight_hostileMakerCallbackCannotReenterController() public {
        address destination = makeAddr("reentry-destination");

        _allowReentryTransfer(destination);

        uint256 units = 1_000e18;

        _seedCredit(units);

        Offer memory offer = _offer(true, TICK_99, uint128(units));
        offer.callback     = address(hostile);
        offer.callbackData = abi.encode(address(almProxy), _attackOffer(units), units);

        _sell(offer, units, 1);

        assertFalse(hostile.reenteredController());

        assertEq(
            hostile.reentryRevertData(),
            abi.encodeWithSignature("ReentrancyGuardReentrantCall()")
        );

        assertEq(loanToken.balanceOf(destination), 0);
    }

    function test_buyMidnight_hostileMakerCallbackCannotDistortTheFill() public {
        uint256 units    = 1_000e18;
        uint256 expected = _buyerAssets(units, TICK_98);

        Offer memory offerA = _offer(false, TICK_98, uint128(units), "group-0", address(ratifier));
        Offer memory offerB = _offer(false, TICK_98, uint128(units), "group-1", address(ratifier));

        offerA.callback     = address(hostile);
        offerA.callbackData = abi.encode(address(almProxy), offerB, units);

        assertEq(_buy(offerA, units, _proxyBalance()), expected);

        assertTrue(hostile.tookOffer());

        assertEq(_credit(),                                        units);
        assertEq(loanToken.balanceOf(address(almProxy)),           10_000_000e18 - expected);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT), 0);
        assertEq(midnight.debt(marketId, address(almProxy)),       0);

        vm.expectRevert(abi.encodeWithSignature("ConsumedUnits()"));
        _buy(offerB, units, expected);
    }

}

// Maker callback that socializes bad debt mid-fill, then restores the price so the maker's own health check passes.
contract SlashingCallback {

    bytes32 constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    IMidnightTestHarness public immutable midnight;
    MockOracle           public immutable oracle;
    address              public immutable victim;
    uint256              public immutable price;

    constructor(address midnight_, MockOracle oracle_, address victim_) {
        midnight = IMidnightTestHarness(midnight_);
        oracle   = oracle_;
        victim   = victim_;
        price    = oracle_.price();
    }

    function approveMidnight(address token) external {
        IERC20(token).approve(address(midnight), type(uint256).max);
    }

    function _slash(Market memory market) internal {
        oracle.setPrice(price / 100);
        midnight.liquidate(market, 0, 0, 0, victim, false, address(this), address(0), "");
        oracle.setPrice(price);
    }

    function onSell(bytes32, Market memory market, uint256, uint256, uint256, address, address, bytes memory)
        external returns (bytes32)
    {
        _slash(market);
        return CALLBACK_SUCCESS;
    }

    function onBuy(bytes32, Market memory market, uint256, uint256, uint256, address, bytes memory)
        external returns (bytes32)
    {
        _slash(market);
        return CALLBACK_SUCCESS;
    }

}

contract ForeignControllerMidnightMidFillSlashTests is MidnightTestBase {

    uint256 constant VICTIM_UNITS = 1_000_000e18;

    address victim = makeAddr("victim");

    SlashingCallback slasher;

    function setUp() public override {
        super.setUp();

        collateralToken.mint(victim, 2_000_000e18);

        vm.startPrank(victim);
        harness.setIsAuthorized(address(ratifier), true, victim);
        collateralToken.approve(MIDNIGHT, type(uint256).max);
        harness.supplyCollateral(market, 0, 2_000_000e18, victim);
        vm.stopPrank();

        Offer memory victimOffer = _offer(false, TICK_98, uint128(VICTIM_UNITS));
        victimOffer.maker                   = victim;
        victimOffer.receiverIfMakerIsSeller = victim;

        _buy(victimOffer, VICTIM_UNITS, _proxyBalance());

        slasher = new SlashingCallback(MIDNIGHT, oracle, victim);

        loanToken.mint(address(slasher), 10_000_000e18);
        slasher.approveMidnight(address(loanToken));
    }

    function test_buyMidnight_slashedMidFill() public {
        uint256 creditBefore = _credit();

        Offer memory offer = _offer(false, TICK_98, 1_000e18);
        offer.callback = address(slasher);

        uint256 maxAssetsIn = _buyerAssets(1_000e18, TICK_98);

        vm.expectRevert("MidnightLib/credit-delta-mismatch");
        _buy(offer, 1_000e18, maxAssetsIn);

        assertEq(_credit(),                       creditBefore);
        assertEq(midnight.lossFactor(marketId),   0);
        assertEq(midnight.debt(marketId, victim), VICTIM_UNITS);
    }

    function test_sellMidnight_slashedMidFill() public {
        uint256 creditBefore = _credit();
        uint256 units        = VICTIM_UNITS / 2;

        Offer memory offer = _offer(true, TICK_99, uint128(units));
        offer.callback = address(slasher);

        vm.expectRevert("MidnightLib/credit-delta-mismatch");
        _sell(offer, units, 1);

        assertEq(_credit(),                       creditBefore);
        assertEq(midnight.lossFactor(marketId),   0);
        assertEq(midnight.debt(marketId, victim), VICTIM_UNITS);
    }

}

contract ForeignControllerMidnightRateLimitPolicyTests is MidnightTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        _seedCredit(SEEDED_UNITS);
    }

    function test_midnightExits_workWithUnlimitedExitKeysAndNoBuyKey() public {
        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, 0, 0);
        rateLimits.setUnlimitedRateLimitData(sellKey);
        rateLimits.setUnlimitedRateLimitData(redeemKey);
        vm.stopPrank();

        uint256 sold     = SEEDED_UNITS / 2;
        uint256 expected = _sellerAssets(sold, TICK_99);

        assertEq(_sell(_offer(true, TICK_99, uint128(sold)), sold, expected), expected);

        _repay(SEEDED_UNITS - sold);

        assertEq(_redeem(SEEDED_UNITS - sold, SEEDED_UNITS - sold), SEEDED_UNITS - sold);

        assertEq(_credit(),                                 0);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),    0);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),   type(uint256).max);
        assertEq(rateLimits.getCurrentRateLimit(redeemKey), type(uint256).max);
    }

    function test_midnight_continuousFeeRoundTrip() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        uint256 units = 1_000_000e18;

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, _proxyBalance()), _buyerAssets(units, TICK_98));

        uint256 creditAtEntry = _credit();

        vm.warp(block.timestamp + 90 days);

        uint256 creditAfterDecay = _credit();

        assertLt(creditAfterDecay, creditAtEntry);
        assertGt(creditAfterDecay, creditAtEntry - creditAtEntry / 100);  // 1% a year is the cap

        uint256 expected = _sellerAssets(creditAfterDecay, TICK_99);

        assertEq(_sell(_offer(true, TICK_99, uint128(creditAfterDecay)), creditAfterDecay, expected), expected);

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

}

contract ForeignControllerMidnightAuthorizationTests is MidnightTestBase {

    function test_midnight_proxyAuthorizesNobody() public {
        uint256 units = 1_000_000e18;

        _seedCredit(units);
        _sell(_offer(true, TICK_99, uint128(units / 2)), units / 2, 1);

        _repay(units / 4);

        assertEq(_redeem(units / 4, units / 4), units / 4);

        assertFalse(harness.isAuthorized(address(almProxy), address(foreignController)));
        assertFalse(harness.isAuthorized(address(almProxy), ALM_RELAYER));
        assertFalse(harness.isAuthorized(address(almProxy), GROVE_EXECUTOR));
        assertFalse(harness.isAuthorized(address(almProxy), maker));
        assertFalse(harness.isAuthorized(address(almProxy), address(ratifier)));
        assertFalse(harness.isAuthorized(address(almProxy), MIDNIGHT));

        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT), 0);
    }

}

abstract contract MidnightDecimalsTestBase is MidnightTestBase {

    function test_midnight_roundTrip() public {
        uint256 units       = 1_000_000 * loanUnit;
        uint256 buySpend    = _buyerAssets(units, TICK_98);
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(loanToken.decimals(), _loanTokenDecimals());

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, buySpend), buySpend);

        assertEq(_credit(),                              units);
        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore - buySpend);
        assertLt(buySpend,                               units);

        uint256 sellUnits    = units / 2;
        uint256 sellProceeds = _sellerAssets(sellUnits, TICK_99);

        assertEq(_sell(_offer(true, TICK_99, uint128(sellUnits)), sellUnits, sellProceeds), sellProceeds);

        assertEq(_credit(), units - sellUnits);

        _repay(units - sellUnits);

        assertEq(_redeem(units - sellUnits, units - sellUnits), units - sellUnits);

        assertEq(_credit(),                              0);
        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore - buySpend + sellProceeds + units - sellUnits);
    }

}

contract ForeignControllerMidnightSixDecimalsTests is MidnightDecimalsTestBase {

    function _loanTokenDecimals() internal override pure returns (uint8) { return 6; }

}

contract ForeignControllerMidnightEightDecimalsTests is MidnightDecimalsTestBase {

    function _loanTokenDecimals()       internal override pure returns (uint8) { return 8; }
    function _collateralTokenDecimals() internal override pure returns (uint8) { return 8; }

}

contract ForeignControllerMidnightLiveMarketTests is MidnightTestBase {

    // Real Base market at block 48,417,793: USDC loan token, cbBTC collateral, maturing 2026-12-25.
    bytes32 constant LIVE_MARKET_ID = 0xf3c7f4711fe76099bb55aabeeceb0010892e6fac3cde4c90415345b8079e1f3c;

    function setUp() public override {
        super.setUp();

        Market memory liveMarket = midnight.toMarket(LIVE_MARKET_ID);

        assertEq(MidnightIdLib.toId(liveMarket), LIVE_MARKET_ID);

        // Field by field because solc cannot copy an array of structs into storage.
        delete market.collateralParams;

        market.chainId        = liveMarket.chainId;
        market.midnight       = liveMarket.midnight;
        market.loanToken      = liveMarket.loanToken;
        market.maturity       = liveMarket.maturity;
        market.rcfThreshold   = liveMarket.rcfThreshold;
        market.enterGate      = liveMarket.enterGate;
        market.liquidatorGate = liveMarket.liquidatorGate;

        for (uint256 i = 0; i < liveMarket.collateralParams.length; i++) {
            market.collateralParams.push(liveMarket.collateralParams[i]);
        }

        marketId        = LIVE_MARKET_ID;
        loanToken       = MockERC20(liveMarket.loanToken);                        // never minted, dealt
        collateralToken = MockERC20(liveMarket.collateralParams[0].token);
        loanUnit        = 10 ** loanToken.decimals();
        collateralUnit  = 10 ** collateralToken.decimals();

        assertEq(loanToken.decimals(),           6);
        assertEq(collateralToken.decimals(),     8);
        assertEq(harness.tickSpacing(marketId), TICK_SPACING);
        assertGt(market.maturity,                block.timestamp);

        deal(address(loanToken),       maker,             100_000_000 * loanUnit);
        deal(address(loanToken),       address(almProxy), 10_000_000  * loanUnit);
        deal(address(collateralToken), maker,             1_000       * collateralUnit);

        vm.startPrank(maker);
        loanToken.approve(MIDNIGHT, type(uint256).max);
        collateralToken.approve(MIDNIGHT, type(uint256).max);
        harness.supplyCollateral(market, 0, 1_000 * collateralUnit, maker);
        vm.stopPrank();

        _wireRateLimitsAndConfig();
    }

    function test_midnightLiveMarket_configIsKeyedByProtocolId() public view {
        MidnightLib.MarketConfig memory config
            = foreignController.midnightMarketConfigs(LIVE_MARKET_ID);

        assertEq(config.maxBuyTick,  TICK_99);
        assertEq(config.minSellTick, TICK_98);
    }

    function test_midnightLiveMarket_roundTrip() public {
        uint256 units         = 1_000_000 * loanUnit;
        uint256 buySpend      = _buyerAssets(units, TICK_98);
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_buy(_offer(false, TICK_98, uint128(units)), units, buySpend), buySpend);

        assertEq(_credit(),                              units);
        assertEq(midnight.debt(marketId, maker),         units);
        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore - buySpend);
        assertLt(buySpend,                               units);

        uint256 sellUnits    = units / 2;
        uint256 sellProceeds = _sellerAssets(sellUnits, TICK_99);

        assertEq(_sell(_offer(true, TICK_99, uint128(sellUnits)), sellUnits, sellProceeds), sellProceeds);

        assertEq(_credit(), units - sellUnits);

        _repay(units - sellUnits);

        assertEq(_redeem(units - sellUnits, units - sellUnits), units - sellUnits);

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
        assertEq(
            loanToken.balanceOf(address(almProxy)),
            balanceBefore - buySpend + sellProceeds + units - sellUnits
        );
    }

}
