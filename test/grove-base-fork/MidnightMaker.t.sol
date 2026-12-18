// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.21;

import { IERC4626 }    from "openzeppelin-contracts/contracts/interfaces/IERC4626.sol";
import { ERC4626Mock } from "openzeppelin-contracts/contracts/mocks/token/ERC4626Mock.sol";

import { IERC20 as IERC20OZ } from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 }          from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

import { IPool as IAavePool } from "aave-v3-origin/src/core/contracts/interfaces/IPool.sol";

import { IRateLimits } from "../../src/interfaces/IRateLimits.sol";

import { AaveLib }    from "../../src/libraries/AaveLib.sol";
import { ERC4626Lib } from "../../src/libraries/ERC4626Lib.sol";

import "./Midnight.t.sol";

interface IFundFillLike {
    function midnight_fundFill(
        bytes32 marketId,
        bool    buy,
        uint256 assets,
        uint256 units,
        uint256 pendingFee
    ) external;
}

interface IERC20Like {
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

// Offer policy lives in the periphery ratifier; everything economic is the controller's.
contract PermissiveRatifier {

    function isRatified(Offer memory, bytes memory, address) external pure returns (bytes32) {
        return keccak256("morpho.midnight.callbackSuccess");
    }

}

// Mirrors the periphery's ProxyBasicFillStrategy, the callback shape production will use.
contract MirrorFundingStrategy {

    using SafeERC20 for IERC20OZ;

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;
    address public immutable controller;

    constructor(address midnight_, address proxy_, address controller_) {
        midnight   = midnight_;
        proxy      = proxy_;
        controller = controller_;
    }

    function onBuy(
        bytes32 marketId,
        Market  memory market,
        uint256 buyerAssets,
        uint256 units,
        uint256 pendingFeeIncrease,
        address buyer,
        bytes   memory
    )
        external returns (bytes32)
    {
        require(msg.sender == midnight, "ProxyBasicFillStrategy/not-midnight");
        require(buyer      == proxy,    "ProxyBasicFillStrategy/buyer-not-proxy");

        IFundFillLike(controller).midnight_fundFill(
            marketId, true, buyerAssets, units, pendingFeeIncrease
        );

        IERC20OZ(market.loanToken).forceApprove(midnight, buyerAssets);

        return CALLBACK_SUCCESS;
    }

    function onSell(
        bytes32 marketId,
        Market  memory market,
        uint256 sellerAssets,
        uint256 units,
        uint256 pendingFeeDecrease,
        address seller,
        address receiver,
        bytes   memory
    )
        public virtual returns (bytes32)
    {
        require(msg.sender == midnight,      "ProxyBasicFillStrategy/not-midnight");
        require(seller     == proxy,         "ProxyBasicFillStrategy/seller-not-proxy");
        require(receiver   == address(this), "ProxyBasicFillStrategy/receiver-not-strategy");

        IERC20OZ(market.loanToken).forceApprove(
            proxy, IERC20OZ(market.loanToken).balanceOf(address(this))
        );

        IFundFillLike(controller).midnight_fundFill(
            marketId, false, sellerAssets, units, pendingFeeDecrease
        );

        return CALLBACK_SUCCESS;
    }

    function rescue(address token) external {
        uint256 amount = IERC20Like(token).balanceOf(address(this));

        require(amount != 0, "ProxyBasicFillStrategy/nothing-to-rescue");

        IERC20Like(token).transfer(proxy, amount);
    }

}

contract ProbingFundingStrategy is MirrorFundingStrategy {

    uint256 public proxyBalanceAtOnSell;
    uint256 public strategyBalanceAtOnSell;

    constructor(address midnight_, address proxy_, address controller_)
        MirrorFundingStrategy(midnight_, proxy_, controller_) {}

    function onSell(
        bytes32 marketId,
        Market  memory market,
        uint256 sellerAssets,
        uint256 units,
        uint256 pendingFeeDecrease,
        address seller,
        address receiver,
        bytes   memory data
    )
        public override returns (bytes32)
    {
        proxyBalanceAtOnSell    = IERC20Like(market.loanToken).balanceOf(proxy);
        strategyBalanceAtOnSell = IERC20Like(market.loanToken).balanceOf(address(this));

        return super.onSell(
            marketId, market, sellerAssets, units, pendingFeeDecrease, seller, receiver, data
        );
    }

}

contract OverReportingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable controller;
    address public immutable proxy;
    address public immutable midnight;

    constructor(address controller_, address proxy_, address midnight_) {
        controller = controller_;
        proxy      = proxy_;
        midnight   = midnight_;
    }

    function onSell(
        bytes32 marketId, Market memory market, uint256 sellerAssets, uint256 units, uint256 pendingFeeDecrease, address, address, bytes memory
    )
        external returns (bytes32)
    {
        IERC20Like(market.loanToken).approve(proxy, IERC20Like(market.loanToken).balanceOf(address(this)));

        IFundFillLike(controller).midnight_fundFill(marketId, false, sellerAssets + 1, units, pendingFeeDecrease);

        return CALLBACK_SUCCESS;
    }

}

contract ProxyDonatingTaker {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;
    address public immutable loanToken;

    uint256 public donation;

    constructor(address midnight_, address proxy_, address loanToken_) {
        midnight  = midnight_;
        proxy     = proxy_;
        loanToken = loanToken_;

        IERC20Like(loanToken_).approve(midnight_, type(uint256).max);
    }

    function take(Offer memory ask, uint256 units, uint256 donation_) external returns (uint256, uint256) {
        donation = donation_;

        return IMidnight(midnight).take(ask, "", units, address(this), address(0), address(this), "");
    }

    function onBuy(bytes32, Market memory, uint256, uint256, uint256, address, bytes memory)
        external returns (bytes32)
    {
        require(msg.sender == midnight, "ProxyDonatingTaker/not-midnight");

        IERC20Like(loanToken).transfer(proxy, donation);

        return CALLBACK_SUCCESS;
    }

}

contract MidnightMakerTestBase is MidnightTestBase {

    event MidnightFillFunded(
        bytes32 indexed id,
        address indexed strategy,
        bool            buy,
        uint256         assets,
        uint256         units
    );

    // Below both buy bounds at any live fee up to the configured ceiling.
    uint16 constant MAKER_BUY_TICK = TICK_98;

    // A buy of one unit rounds to zero assets, which fundFill refuses before the checks under test.
    uint256 constant PROBE_UNITS = 1e18;

    uint256 constant MAX_OFFER_SIZE   = 2_000_000e18;

    bytes32 constant BUY_GROUP  = "grove-midnight-buy";
    bytes32 constant SELL_GROUP = "grove-midnight-sell";

    PermissiveRatifier    makerRatifier;
    MirrorFundingStrategy strategy;

    address taker = makeAddr("taker");

    function setUp() public virtual override {
        super.setUp();

        makerRatifier = new PermissiveRatifier();

        strategy = new MirrorFundingStrategy(
            MIDNIGHT, address(almProxy), address(foreignController)
        );

        _enableMake(MAX_OFFER_SIZE);

        vm.startPrank(GROVE_EXECUTOR);
        foreignController.setMidnightRatifierAuthorization(address(makerRatifier), true);
        foreignController.setMidnightStrategy(address(strategy), true);
        rateLimits.setRateLimitData(_strategyBuyKey(address(strategy)),  5_000_000e18, 0);
        rateLimits.setRateLimitData(_strategySellKey(address(strategy)), 5_000_000e18, 0);
        vm.stopPrank();

        // Selling units into our buy offer puts the taker short, which Midnight collateralises.
        collateralToken.mint(taker, 100_000_000 * collateralUnit);
        loanToken.mint(taker, 100_000_000 * loanUnit);

        vm.startPrank(taker);
        loanToken.approve(MIDNIGHT, type(uint256).max);
        collateralToken.approve(MIDNIGHT, type(uint256).max);
        harness.supplyCollateral(market, 0, 10_000_000 * collateralUnit, taker);
        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** Test helpers                                                                           ***/
    /**********************************************************************************************/

    function _makerOffer(bool buy, uint256 tick, uint128 maxUnits)
        internal view returns (Offer memory)
    {
        return _makerOfferInGroup(buy, tick, maxUnits, buy ? BUY_GROUP : SELL_GROUP);
    }

    function _makerOfferInGroup(bool buy, uint256 tick, uint128 maxUnits, bytes32 group)
        internal view returns (Offer memory)
    {
        return Offer({
            market                  : market,
            buy                     : buy,
            maker                   : address(almProxy),
            start                   : block.timestamp,
            expiry                  : block.timestamp + 1 days,
            tick                    : tick,
            group                   : group,
            callback                : address(strategy),
            callbackData            : new bytes(0),
            receiverIfMakerIsSeller : buy ? address(0) : address(strategy),
            ratifier                : address(makerRatifier),
            reduceOnly              : !buy,
            maxUnits                : maxUnits,
            maxAssets               : 0,
            continuousFeeCap        : MidnightLib._continuousFeePerSecond(MAX_CONTINUOUS_FEE_CBP)
        });
    }

    function _take(Offer memory offer, uint256 units)
        internal returns (uint256 buyerAssets, uint256 sellerAssets)
    {
        vm.prank(taker);
        return midnight.take(
            offer, "", units, taker, offer.buy ? taker : address(0), address(0), ""
        );
    }

    function _expectTakeRevert(Offer memory offer, uint256 units, bytes memory reason) internal {
        vm.prank(taker);
        vm.expectRevert(reason);
        midnight.take(
            offer, "", units, taker, offer.buy ? taker : address(0), address(0), ""
        );
    }

    function _makerBuyerAssets(uint256 units, uint256 tick) internal pure returns (uint256) {
        return units * MidnightTickLib.tickToPrice(tick) / 1e18;
    }

    // Restates the current bounds, since the setter writes every field.
    function _enableMake(uint256 maxMakeOfferSize) internal {
        MidnightLib.MarketConfig memory config = foreignController.midnightMarketConfigs(marketId);

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightMarketConfig(
            market,
            config.maxBuyTick,
            config.minSellTick,
            config.minBuyYield,
            config.maxSellYield,
            config.maxContinuousFee,
            config.maxLossFactor,
            maxMakeOfferSize
        );
    }

    function _disableMake() internal {
        vm.prank(ALM_FREEZER);
        foreignController.disableMidnightMake(marketId);
    }

    function _disableMidnightStrategy(address strategy_) internal {
        vm.prank(ALM_FREEZER);
        foreignController.disableMidnightStrategy(strategy_);
    }

    function _strategyBuyKey(address strategy_) internal view returns (bytes32) {
        return RateLimitHelpers.makeAddressBytes32Key(
            MidnightLib.LIMIT_MIDNIGHT_STRATEGY_BUY, strategy_, marketId
        );
    }

    function _strategySellKey(address strategy_) internal view returns (bytes32) {
        return RateLimitHelpers.makeAddressBytes32Key(
            MidnightLib.LIMIT_MIDNIGHT_STRATEGY_SELL, strategy_, marketId
        );
    }

    function _mockStrategyBindings(address strategy_) internal {
        vm.mockCall(strategy_, abi.encodeWithSignature("proxy()"),    abi.encode(address(almProxy)));
        vm.mockCall(strategy_, abi.encodeWithSignature("midnight()"), abi.encode(MIDNIGHT));
    }

    function _onboardStrategy(address strategy_, uint256 maxAmount) internal {
        vm.startPrank(GROVE_EXECUTOR);
        foreignController.setMidnightStrategy(strategy_, true);
        rateLimits.setRateLimitData(_strategyBuyKey(strategy_),  maxAmount, 0);
        rateLimits.setRateLimitData(_strategySellKey(strategy_), maxAmount, 0);
        vm.stopPrank();
    }

}

contract ForeignControllerMidnightMakerBuyLifecycleTests is MidnightMakerTestBase {

    function test_makerBuy_dustFillRevertsZeroAssets() public {
        assertEq(_makerBuyerAssets(1, MAKER_BUY_TICK), 0);

        vm.expectCall(
            address(foreignController),
            abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector, marketId, true, 0, 1)
        );
        _expectTakeRevert(_makerOffer(true, MAKER_BUY_TICK, 1_000_000e18), 1, "MidnightLib/zero-assets");
    }

    function test_makerBuy_lifecycle() public {
        uint256 units    = 1_000_000e18;
        uint256 expected = _makerBuyerAssets(units, MAKER_BUY_TICK);

        assertEq(_credit(),                                     0);
        assertEq(midnight.debt(marketId, address(almProxy)),    0);
        assertEq(loanToken.balanceOf(address(almProxy)),        10_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),        5_000_000e18);

        uint256 takerBalanceBefore = loanToken.balanceOf(taker);

        ( uint256 buyerAssets, uint256 sellerAssets )
            = _take(_makerOffer(true, MAKER_BUY_TICK, uint128(units)), units);

        assertEq(buyerAssets,  expected);
        assertEq(sellerAssets, units * (MidnightTickLib.tickToPrice(MAKER_BUY_TICK) - _settlementFee()) / 1e18);

        assertEq(_credit(),                                  units);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        assertEq(loanToken.balanceOf(address(almProxy)), 10_000_000e18 - buyerAssets);
        assertEq(loanToken.balanceOf(taker),             takerBalanceBefore + sellerAssets);

        assertEq(loanToken.balanceOf(address(strategy)),             0);
        assertEq(loanToken.allowance(address(strategy), MIDNIGHT),   0);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT),   0);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),  5_000_000e18 - buyerAssets);
    }

    function test_makerBuy_fundingEventReconcilesWithTake() public {
        uint256 units = 500_000e18;

        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, uint128(units));

        vm.expectEmit(address(foreignController));
        emit MidnightFillFunded(
            marketId, address(strategy), true, _makerBuyerAssets(units, MAKER_BUY_TICK), units
        );

        vm.prank(taker);
        midnight.take(offer, "", units, taker, taker, address(0), "");
    }

    function test_makerBuy_partialFillsShareTheGroupCap() public {
        uint256 units = 1_000_000e18;

        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, uint128(units));

        _take(offer, 400_000e18);
        _take(offer, 600_000e18);

        assertEq(_credit(), units);

        _expectTakeRevert(offer, 1, abi.encodeWithSignature("ConsumedUnits()"));
    }

    function test_makerBuy_priceCeilingBoundary() public {
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        _take(_makerOffer(true, 4296, 1_000e18), 1_000e18);

        _expectTakeRevert(
            _makerOffer(true, 4300, 2_000e18), 1_000e18, "MidnightLib/fill-yield-too-low"
        );
    }

    function test_makerBuy_yieldBoundUsesTheLiveFee() public {
        uint256 ceilingBound = MidnightLib._maxBuyPrice(
            MIN_BUY_YIELD, _timeToMaturity(), MidnightLib.MAX_CONTINUOUS_FEE
        );
        uint256 liveBound = MidnightLib._maxBuyPrice(MIN_BUY_YIELD, _timeToMaturity(), 0);

        assertEq(midnight.continuousFee(marketId), 0);

        uint256 betweenTick = TICK_98;
        while (MidnightTickLib.tickToPrice(betweenTick) <= ceilingBound) betweenTick += TICK_SPACING;

        uint256 aboveTick = betweenTick;
        while (MidnightTickLib.tickToPrice(aboveTick) <= liveBound) aboveTick += TICK_SPACING;

        assertGt(aboveTick, betweenTick);

        _setConfig(uint16(aboveTick), TICK_98, MAX_CONTINUOUS_FEE_CBP);

        _expectTakeRevert(
            _makerOffer(true, aboveTick, 1_000e18), 1_000e18, "MidnightLib/fill-yield-too-low"
        );

        Offer memory offer = _makerOffer(true, betweenTick, 2_000e18);

        _take(offer, 1_000e18);

        assertEq(_credit(), 1_000e18);

        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        _expectTakeRevert(offer, 1_000e18, "MidnightLib/fill-yield-too-low");
    }

    function test_makerBuy_settlementFeeFallsEntirelyOnTheTaker() public {
        _setFees(5, 0.0025e18, 0);

        assertGt(_settlementFee(), 0);

        uint256 units = 500_000e18;

        uint256 takerBalanceBefore = loanToken.balanceOf(taker);

        ( uint256 buyerAssets, uint256 sellerAssets )
            = _take(_makerOffer(true, MAKER_BUY_TICK, uint128(units)), units);

        assertEq(buyerAssets,  _makerBuyerAssets(units, MAKER_BUY_TICK));
        assertLt(sellerAssets, buyerAssets);

        assertEq(loanToken.balanceOf(taker) - takerBalanceBefore, sellerAssets);
    }

    function test_makerBuy_offerSizeCeilingBindsBeforeTheBuyLimit() public {
        _enableMake(1_000e18);

        _expectTakeRevert(
            _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18),
            1_000_000e18,
            "MidnightLib/offer-size-too-large"
        );
    }

}

contract ForeignControllerMidnightMakerSellLifecycleTests is MidnightMakerTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        _seedCredit(SEEDED_UNITS);
    }

    function test_makerSell_lifecycle() public {
        uint256 units = 400_000e18;

        uint256 proxyBalanceBefore = loanToken.balanceOf(address(almProxy));
        uint256 buyLimitBefore     = rateLimits.getCurrentRateLimit(buyKey);

        ( uint256 buyerAssets, uint256 sellerAssets )
            = _take(_makerOffer(false, TICK_98, uint128(units)), units);

        assertEq(sellerAssets, _makerSellerAssets(units, TICK_98));
        assertEq(
            buyerAssets,
            (units * (MidnightTickLib.tickToPrice(TICK_98) + _settlementFee()) + 1e18 - 1) / 1e18
        );

        assertEq(_credit(),                                  SEEDED_UNITS - units);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        assertEq(loanToken.balanceOf(address(almProxy)), proxyBalanceBefore + sellerAssets);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),  buyLimitBefore);
        assertEq(rateLimits.getCurrentRateLimit(sellKey), 5_000_000e18 - sellerAssets);
    }

    function test_makerSell_cannotGoShort() public {
        uint256 units = SEEDED_UNITS + 1;

        _expectTakeRevert(
            _makerOffer(false, TICK_98, uint128(units)),
            units,
            abi.encodeWithSignature("MakerCreditOrDebtIncreased()")
        );
    }

    function test_makerSell_dustFillRevertsZeroAssets() public {
        assertEq(_makerSellerAssets(1, 0), 0);

        vm.expectCall(
            address(foreignController),
            abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector, marketId, false, 0, 1)
        );
        _expectTakeRevert(_makerOffer(false, 0, uint128(400_000e18)), 1, "MidnightLib/zero-assets");
    }

    function test_makerSell_strategyEndsEmptyWithNoAllowance() public {
        _take(_makerOffer(false, TICK_98, uint128(400_000e18)), 400_000e18);

        assertEq(loanToken.balanceOf(address(strategy)),                     0);
        assertEq(loanToken.allowance(address(strategy), address(almProxy)), 0);
        assertEq(loanToken.allowance(address(strategy), MIDNIGHT),          0);
        assertEq(loanToken.allowance(address(almProxy), MIDNIGHT),          0);
    }

    function test_makerSell_proceedsLandInTheStrategyNotTheProxy() public {
        ProbingFundingStrategy probe = new ProbingFundingStrategy(
            MIDNIGHT, address(almProxy), address(foreignController)
        );

        _onboardStrategy(address(probe), 5_000_000e18);

        uint256 units = 400_000e18;

        Offer memory offer = _makerOffer(false, TICK_98, uint128(units));

        offer.callback                = address(probe);
        offer.receiverIfMakerIsSeller = address(probe);

        uint256 proxyBefore = loanToken.balanceOf(address(almProxy));

        ( , uint256 sellerAssets ) = _take(offer, units);

        assertGt(sellerAssets, 0);

        assertEq(probe.proxyBalanceAtOnSell(),    proxyBefore);
        assertEq(probe.strategyBalanceAtOnSell(), sellerAssets);

        assertEq(loanToken.balanceOf(address(probe)),                     0);
        assertEq(loanToken.allowance(address(probe), address(almProxy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)),                  proxyBefore + sellerAssets);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),                         5_000_000e18 - sellerAssets);
        assertEq(rateLimits.getCurrentRateLimit(_strategySellKey(address(probe))), 5_000_000e18 - sellerAssets);
    }

    function test_makerSell_proxyInflowDuringTheFillIsNotCounted() public {
        ProxyDonatingTaker donor = new ProxyDonatingTaker(MIDNIGHT, address(almProxy), address(loanToken));

        loanToken.mint(address(donor), 10_000_000e18);

        uint256 units    = 400_000e18;
        uint256 donation = 123_456e18;

        uint256 proxyBefore        = loanToken.balanceOf(address(almProxy));
        uint256 sellBefore         = rateLimits.getCurrentRateLimit(sellKey);
        uint256 strategySellBefore = rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy)));

        ( , uint256 sellerAssets ) = donor.take(_makerOffer(false, TICK_98, uint128(units)), units, donation);

        assertEq(sellerAssets, _makerSellerAssets(units, TICK_98));

        assertEq(loanToken.balanceOf(address(almProxy)), proxyBefore + donation + sellerAssets);
        assertEq(loanToken.balanceOf(address(strategy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey), sellBefore - sellerAssets);
        assertEq(
            rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy))),
            strategySellBefore - sellerAssets
        );
    }

    function test_makerSell_donationInTheStrategyIsCounted() public {
        uint256 units    = 400_000e18;
        uint256 donation = 1_000e18;

        loanToken.mint(address(strategy), donation);

        uint256 proxyBefore        = loanToken.balanceOf(address(almProxy));
        uint256 sellBefore         = rateLimits.getCurrentRateLimit(sellKey);
        uint256 strategySellBefore = rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy)));

        vm.expectEmit(address(foreignController));
        emit MidnightFillFunded(
            marketId, address(strategy), false, _makerSellerAssets(units, TICK_98) + donation, units
        );

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, TICK_98, uint128(units)), units);

        assertEq(loanToken.balanceOf(address(strategy)),                     0);
        assertEq(loanToken.allowance(address(strategy), address(almProxy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)),                     proxyBefore + sellerAssets + donation);

        assertEq(rateLimits.getCurrentRateLimit(sellKey), sellBefore - sellerAssets - donation);
        assertEq(
            rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy))),
            strategySellBefore - sellerAssets - donation
        );
    }

    function test_makerSell_donationDoesNotRelaxTickFloor() public {
        uint256 units = 400_000e18;
        uint256 tick  = TICK_98 - TICK_SPACING;

        uint256 floorAssets = (units * MidnightTickLib.tickToPrice(TICK_98) + 1e18 - 1) / 1e18;
        uint256 reported    = _makerSellerAssets(units, tick);

        assertLt(reported, floorAssets);

        loanToken.mint(address(strategy), floorAssets - reported);

        _expectTakeRevert(_makerOffer(false, tick, uint128(units)), units, "MidnightLib/fill-price-too-low");
    }

    function test_makerSell_overReportedProceedsRevert() public {
        OverReportingStrategy liar = new OverReportingStrategy(address(foreignController), address(almProxy), MIDNIGHT);

        _onboardStrategy(address(liar), 5_000_000e18);

        Offer memory offer = _makerOffer(false, TICK_98, uint128(400_000e18));

        offer.callback                = address(liar);
        offer.receiverIfMakerIsSeller = address(liar);

        _expectTakeRevert(offer, 400_000e18, "MidnightLib/proceeds-below-reported");
    }

    function test_makerSell_exhaustedSellLimitMakesTheAskUnfillable() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(sellKey, 1, 0);

        _expectTakeRevert(
            _makerOffer(false, TICK_98, uint128(400_000e18)),
            400_000e18,
            "RateLimits/rate-limit-exceeded"
        );
    }

    function test_makerSell_offerSizeCeilingMakesTheAskUnfillable() public {
        _enableMake(1);

        _expectTakeRevert(
            _makerOffer(false, TICK_98, uint128(400_000e18)),
            400_000e18,
            "MidnightLib/offer-size-too-large"
        );
    }

    function test_makerSell_disabledMakeMakesTheAskUnfillable() public {
        _disableMake();

        _expectTakeRevert(
            _makerOffer(false, TICK_98, uint128(400_000e18)),
            400_000e18,
            "MidnightLib/make-not-enabled"
        );
    }

}

contract ForeignControllerMidnightMakerRetroactivityTests is MidnightMakerTestBase {

    uint256 units = 1_000_000e18;

    // Proves the offer was live before the change, so the later revert is the change and not the offer.
    function _restingBuyOffer() internal returns (Offer memory offer) {
        offer = _makerOffer(true, MAKER_BUY_TICK, uint128(units));

        _take(offer, PROBE_UNITS);
    }

    function test_retroactivity_tighteningMaxBuyTick() public {
        Offer memory offer = _restingBuyOffer();

        _setConfig(MAKER_BUY_TICK - 4, TICK_98, MAX_CONTINUOUS_FEE_CBP);

        _expectTakeRevert(offer, PROBE_UNITS, "MidnightLib/fill-price-too-high");
    }

    function test_retroactivity_offboardingTheStrategy() public {
        Offer memory offer = _restingBuyOffer();

        _onboardStrategy(address(strategy), 0);

        _expectTakeRevert(offer, PROBE_UNITS, "RateLimits/zero-maxAmount");
    }

    function test_retroactivity_disablingTheStrategy() public {
        Offer memory offer = _restingBuyOffer();

        _disableMidnightStrategy(address(strategy));

        _expectTakeRevert(offer, PROBE_UNITS, "FC/strategy-not-enabled");
    }

    function test_retroactivity_disablingMake() public {
        Offer memory offer = _restingBuyOffer();

        _disableMake();

        _expectTakeRevert(offer, PROBE_UNITS, "MidnightLib/make-not-enabled");
    }

    function test_retroactivity_expiry() public {
        Offer memory offer = _restingBuyOffer();

        vm.warp(offer.expiry + 1);

        _expectTakeRevert(offer, 1, abi.encodeWithSignature("OfferExpired()"));
    }

    function test_retroactivity_groupCancellationIsPerDirection() public {
        _seedCredit(500_000e18);

        Offer memory buyOffer  = _makerOffer(true,  MAKER_BUY_TICK, uint128(units));
        Offer memory sellOffer = _makerOffer(false, TICK_98, 400_000e18);

        vm.prank(ALM_RELAYER);
        foreignController.cancelMidnightOfferGroup(BUY_GROUP);

        _expectTakeRevert(buyOffer, 1, abi.encodeWithSignature("ConsumedUnits()"));

        ( , uint256 sellerAssets ) = _take(sellOffer, 400_000e18);

        assertEq(sellerAssets, _makerSellerAssets(400_000e18, TICK_98));
    }

    function test_retroactivity_deauthorisingTheRatifier() public {
        Offer memory offer = _restingBuyOffer();

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightRatifierAuthorization(address(makerRatifier), false);

        _expectTakeRevert(offer, 1, abi.encodeWithSignature("RatifierUnauthorized()"));
    }

}

contract ForeignControllerMidnightMakerFreeGroupTests is MidnightMakerTestBase {

    uint256 constant UNITS = 400_000e18;

    bytes32 constant GROUP_A = keccak256("ops-group-a");
    bytes32 constant GROUP_B = keccak256("ops-group-b");
    bytes32 constant GROUP_C = keccak256("ops-group-c");

    function setUp() public override {
        super.setUp();

        _seedCredit(1_000_000e18);
    }

    function test_freeGroups_offersFillInAnyGroup() public {
        ( uint256 buyerAssets, ) =
            _take(_makerOfferInGroup(true, MAKER_BUY_TICK, uint128(UNITS), GROUP_A), UNITS);

        assertEq(buyerAssets, _makerBuyerAssets(UNITS, MAKER_BUY_TICK));

        _take(_makerOfferInGroup(true, MAKER_BUY_TICK, uint128(UNITS), GROUP_B), UNITS);

        ( , uint256 sellerAssets ) =
            _take(_makerOfferInGroup(false, TICK_98, uint128(UNITS), GROUP_C), UNITS);

        assertEq(sellerAssets, _makerSellerAssets(UNITS, TICK_98));

        assertEq(harness.consumed(address(almProxy), GROUP_A), UNITS);
        assertEq(harness.consumed(address(almProxy), GROUP_B), UNITS);
        assertEq(harness.consumed(address(almProxy), GROUP_C), UNITS);
    }

    function test_freeGroups_relayerRetiresAnArbitraryGroup() public {
        vm.prank(ALM_RELAYER);
        foreignController.cancelMidnightOfferGroup(GROUP_A);

        assertEq(harness.consumed(address(almProxy), GROUP_A), type(uint128).max);

        _expectTakeRevert(
            _makerOfferInGroup(true, MAKER_BUY_TICK, uint128(UNITS), GROUP_A),
            PROBE_UNITS,
            abi.encodeWithSignature("ConsumedUnits()")
        );

        _take(_makerOfferInGroup(true, MAKER_BUY_TICK, uint128(UNITS), GROUP_B), UNITS);
    }

    function test_freeGroups_freezerRetiresAnArbitraryGroup() public {
        vm.prank(ALM_FREEZER);
        foreignController.cancelMidnightOfferGroup(GROUP_C);

        assertEq(harness.consumed(address(almProxy), GROUP_C), type(uint128).max);

        _expectTakeRevert(
            _makerOfferInGroup(false, TICK_98, uint128(UNITS), GROUP_C),
            UNITS,
            abi.encodeWithSignature("ConsumedUnits()")
        );

        _take(_makerOfferInGroup(false, TICK_98, uint128(UNITS), GROUP_B), UNITS);
    }

}

contract ForeignControllerMidnightMakerKillSwitchTests is MidnightMakerTestBase {

    uint256 constant UNITS = 1_000_000e18;

    function _expectFreshOfferRejected(bytes memory reason) internal {
        _expectTakeRevert(_makerOffer(true, MAKER_BUY_TICK, uint128(UNITS)), PROBE_UNITS, reason);
    }

    function test_killSwitch_groupCancellationClosesTheWholeBuySide() public {
        vm.prank(ALM_RELAYER);
        foreignController.cancelMidnightOfferGroup(BUY_GROUP);

        _expectFreshOfferRejected(abi.encodeWithSignature("ConsumedUnits()"));
    }

    function test_killSwitch_strategyOffboarding() public {
        _onboardStrategy(address(strategy), 0);

        _expectFreshOfferRejected("RateLimits/zero-maxAmount");
    }

    function test_killSwitch_strategyDisable() public {
        _disableMidnightStrategy(address(strategy));

        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _expectFreshOfferRejected("FC/strategy-not-enabled");
    }

    function test_killSwitch_makeDisable() public {
        _disableMake();

        _expectFreshOfferRejected("MidnightLib/make-not-enabled");
    }

    function test_killSwitch_ratifierDeauthorisation() public {
        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightRatifierAuthorization(address(makerRatifier), false);

        _expectFreshOfferRejected(abi.encodeWithSignature("RatifierUnauthorized()"));
    }

    function test_killSwitch_makeDisableLeavesTheTakerPathWorking() public {
        _disableMake();

        _expectFreshOfferRejected("MidnightLib/make-not-enabled");

        assertGt(_seedCredit(100_000e18), 0);
    }

}

contract ForeignControllerMidnightMakerAttackTests is MidnightMakerTestBase {

    // The taker picks takerCallback, so it can name our strategy and fire the opposite callback.
    function test_attack_takerNamesOurStrategyAsItsOwnCallbackOnMakerBuy() public {
        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        vm.prank(taker);
        vm.expectRevert("ProxyBasicFillStrategy/seller-not-proxy");
        midnight.take(offer, "", PROBE_UNITS, taker, taker, address(strategy), "");
    }

    function test_attack_takerNamesOurStrategyAsItsOwnCallbackOnMakerSell() public {
        _seedCredit(1_000_000e18);

        Offer memory offer = _makerOffer(false, TICK_98, 1_000_000e18);

        vm.prank(taker);
        vm.expectRevert("ProxyBasicFillStrategy/buyer-not-proxy");
        midnight.take(offer, "", PROBE_UNITS, taker, address(0), address(strategy), "");
    }

    address attacker = makeAddr("attacker");

    function test_attack_fabricatedOfferWithAttackerRatifier() public {
        PermissiveRatifier attackerRatifier = new PermissiveRatifier();

        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        offer.ratifier = address(attackerRatifier);

        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSignature("RatifierUnauthorized()"));
        midnight.take(offer, "", 1, taker, taker, address(0), "");
    }

    function test_attack_attackerOfferNamingOurStrategy() public {
        PermissiveRatifier attackerRatifier = new PermissiveRatifier();

        collateralToken.mint(attacker, 100_000_000 * collateralUnit);

        vm.startPrank(attacker);
        collateralToken.approve(MIDNIGHT, type(uint256).max);
        harness.supplyCollateral(market, 0, 10_000_000 * collateralUnit, attacker);
        harness.setIsAuthorized(address(attackerRatifier), true, attacker);
        vm.stopPrank();

        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        offer.maker    = attacker;
        offer.ratifier = address(attackerRatifier);

        vm.prank(taker);
        vm.expectRevert("ProxyBasicFillStrategy/buyer-not-proxy");
        midnight.take(offer, "", 1_000e18, taker, taker, address(0), "");
    }

    function test_attack_directFundFillFromAnUnfundedAddress() public {
        vm.prank(attacker);
        vm.expectRevert("FC/strategy-not-enabled");
        foreignController.midnight_fundFill(marketId, true, 1, 1_000e18, 0);

        _mockStrategyBindings(attacker);

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightStrategy(attacker, true);

        vm.prank(attacker);
        vm.expectRevert("RateLimits/zero-maxAmount");
        foreignController.midnight_fundFill(marketId, true, 1, 1_000e18, 0);
    }

    function test_attack_directFundFillFromTheOnboardedStrategy() public {
        uint256 proxyBalanceBefore = loanToken.balanceOf(address(almProxy));

        vm.prank(address(strategy));
        foreignController.midnight_fundFill(marketId, true, 1_000e18, 1_000_000e18, 0);

        assertEq(loanToken.balanceOf(address(strategy)), 1_000e18);
        assertEq(loanToken.balanceOf(address(almProxy)), proxyBalanceBefore - 1_000e18);

        strategy.rescue(address(loanToken));

        assertEq(loanToken.balanceOf(address(strategy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)), proxyBalanceBefore);
    }

    function test_attack_directFundFillAboveThePriceBound() public {
        vm.prank(address(strategy));
        vm.expectRevert("MidnightLib/fill-price-too-high");
        foreignController.midnight_fundFill(marketId, true, 1_000_000e18, 1_000_000e18, 0);
    }

    function test_attack_directSellFillCannotCreateBuyCapacity() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, 5_000_000e18, 0, 1_000_000e18, block.timestamp);

        loanToken.mint(address(strategy), 500_000e18);

        uint256 proxyBalanceBefore = loanToken.balanceOf(address(almProxy));

        vm.startPrank(address(strategy));
        loanToken.approve(address(almProxy), 500_000e18);
        foreignController.midnight_fundFill(marketId, false, 500_000e18, 500_000e18, 0);
        vm.stopPrank();

        assertEq(loanToken.balanceOf(address(strategy)), 0);
        assertEq(loanToken.balanceOf(address(almProxy)), proxyBalanceBefore + 500_000e18);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),  1_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(sellKey), 5_000_000e18 - 500_000e18);
    }

    function test_attack_directSellFillFromAnEmptyStrategyReverts() public {
        vm.prank(address(strategy));
        vm.expectRevert("MidnightLib/proceeds-below-reported");
        foreignController.midnight_fundFill(marketId, false, 500_000e18, 500_000e18, 0);
    }

    function test_attack_noOpTakePokeOnAConsumedOffer() public {
        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        _take(offer, 1_000_000e18);

        _expectTakeRevert(offer, 1, abi.encodeWithSignature("ConsumedUnits()"));
    }

    function test_attack_takerCannotRedirectTheProxyPosition() public {
        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        vm.prank(taker);
        midnight.take(offer, "", 1_000e18, taker, taker, address(0), "");

        assertEq(_credit(), 1_000e18);
    }

    function test_attack_proxyCannotTakeItsOwnOffer() public {
        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        vm.prank(address(almProxy));
        vm.expectRevert(abi.encodeWithSignature("SelfTake()"));
        midnight.take(offer, "", 1, address(almProxy), address(almProxy), address(0), "");
    }

}

contract ForeignControllerMidnightMakerInvariantTests is MidnightMakerTestBase {

    function test_invariant_debtStaysZeroAcrossAMixedBook() public {
        _seedCredit(1_000_000e18);

        _take(_makerOffer(true, MAKER_BUY_TICK, 800_000e18), 800_000e18);

        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        _take(_makerOffer(false, TICK_98, 600_000e18), 600_000e18);

        assertEq(midnight.debt(marketId, address(almProxy)), 0);
        assertEq(_credit(), 1_000_000e18 + 800_000e18 - 600_000e18);
    }

    function test_invariant_limitsMatchTokenMovement() public {
        uint256 units = 900_000e18;

        uint256 proxyBalanceBefore = loanToken.balanceOf(address(almProxy));

        ( uint256 buyerAssets, ) = _take(_makerOffer(true, MAKER_BUY_TICK, uint128(units)), units);

        uint256 spent = proxyBalanceBefore - loanToken.balanceOf(address(almProxy));

        assertEq(spent, buyerAssets);
        assertEq(5_000_000e18 - rateLimits.getCurrentRateLimit(buyKey), spent);
    }

}

contract ForeignControllerMidnightMakerMaturityTests is MidnightMakerTestBase {

    function _straddlingBuyOffer() internal view returns (Offer memory offer) {
        offer = _makerOffer(true, MAKER_BUY_TICK, 1_000_000e18);

        offer.start  = market.maturity - 1 hours;
        offer.expiry = market.maturity + 1 hours;
    }

    function test_maturity_protocolBlocksAShortSellerPostMaturity() public {
        Offer memory offer = _straddlingBuyOffer();

        vm.warp(market.maturity + 30 minutes);

        _expectTakeRevert(
            offer, 1_000e18, abi.encodeWithSignature("CannotIncreaseDebtPostMaturity()")
        );
    }

    function test_maturity_creditHoldingTakerCanStillFill() public {
        _seedCredit(1_000_000e18);

        _take(_makerOffer(false, TICK_98, 500_000e18), 500_000e18);

        Offer memory offer = _straddlingBuyOffer();

        vm.warp(market.maturity + 30 minutes);

        uint256 creditBefore = _credit();

        ( uint256 buyerAssets, ) = _take(offer, 100_000e18);

        assertEq(_credit(),                                  creditBefore + 100_000e18);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        // At maturity the yield bound stops binding, so maxBuyTick is the only price guard left.
        assertLe(buyerAssets, 100_000e18 * MidnightTickLib.tickToPrice(MAKER_BUY_TICK) / 1e18);
    }

}

contract FundFillReenterer {

    bytes32 constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;

    address public controller;
    bytes32 public marketId;

    bool  public reentered;
    bytes public revertData;

    constructor(address midnight_, address proxy_) {
        midnight = midnight_;
        proxy    = proxy_;
    }

    function approveMidnight(address token) external {
        IERC20(token).approve(midnight, type(uint256).max);
    }

    function arm(address controller_, bytes32 marketId_) external {
        controller = controller_;
        marketId   = marketId_;
    }

    function onBuy(
        bytes32, Market memory, uint256, uint256 units, uint256, address, bytes memory
    )
        external returns (bytes32)
    {
        _reenter(units);
        return CALLBACK_SUCCESS;
    }

    function onSell(
        bytes32, Market memory, uint256, uint256 units, uint256, address, address, bytes memory
    )
        external returns (bytes32)
    {
        _reenter(units);
        return CALLBACK_SUCCESS;
    }

    // Deliberately well inside any configured price bound, so the guard is the only thing left.
    function _reenter(uint256 units) internal {
        (bool ok, bytes memory ret) = controller.call(
            abi.encodeWithSignature(
                "midnight_fundFill(bytes32,bool,uint256,uint256,uint256)",
                marketId, true, units / 2, units, 0
            )
        );

        reentered  = ok;
        revertData = ret;
    }

}

contract ForeignControllerMidnightMakerReentrancyTests is MidnightMakerTestBase {

    FundFillReenterer reenterer;

    function setUp() public override {
        super.setUp();

        reenterer = new FundFillReenterer(MIDNIGHT, address(almProxy));

        reenterer.arm(address(foreignController), marketId);

        loanToken.mint(address(reenterer), 10_000_000e18);
        reenterer.approveMidnight(address(loanToken));

        _enableMake(MAX_OFFER_SIZE);

        // Onboarded like a real strategy, so only the reentrancy guard is left to stop it.
        _onboardStrategy(address(reenterer), 5_000_000e18);
    }

    function _assertGuardBlockedTheFill() internal view {
        assertFalse(reenterer.reentered());

        assertEq(
            reenterer.revertData(),
            abi.encodeWithSignature("ReentrancyGuardReentrantCall()")
        );
    }

    function test_buyMidnight_makerCallbackCannotFundFill() public {
        uint256 units    = 1_000e18;
        uint256 expected = _buyerAssets(units, TICK_99);

        Offer memory offer = _offer(false, TICK_99, uint128(units));
        offer.callback     = address(reenterer);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        assertEq(_buy(offer, units, _proxyBalance()), expected);

        _assertGuardBlockedTheFill();

        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore - expected);
        assertEq(_credit(),                              units);

        // The proxy pays on this leg, so nothing should have reached the callback at all.
        assertEq(loanToken.balanceOf(address(reenterer)), 10_000_000e18);
    }

    function test_sellMidnight_makerCallbackCannotFundFill() public {
        uint256 units = 1_000e18;

        _seedCredit(units);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        Offer memory offer = _offer(true, TICK_99, uint128(units));
        offer.callback     = address(reenterer);

        uint256 received = _sell(offer, units, 1);

        _assertGuardBlockedTheFill();

        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore + received);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        // The callback is the payer on this leg, so it is out exactly the buyer's side and no more.
        assertEq(
            loanToken.balanceOf(address(reenterer)),
            10_000_000e18 - _buyerAssets(units, TICK_99)
        );
    }

    function test_midnight_fundFill_unfundedCallerIsRejectedOutrightAnyway() public {
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        vm.expectRevert("FC/strategy-not-enabled");
        foreignController.midnight_fundFill(marketId, true, 1, 1_000e18, 0);

        _mockStrategyBindings(stranger);

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightStrategy(stranger, true);

        vm.prank(stranger);
        vm.expectRevert("RateLimits/zero-maxAmount");
        foreignController.midnight_fundFill(marketId, true, 1, 1_000e18, 0);
    }

}

// Claims the whole fill as pending fee, the most a strategy could report.
contract FeeInflatingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable controller;
    address public immutable proxy;
    address public immutable midnight;

    constructor(address controller_, address proxy_, address midnight_) {
        controller = controller_;
        proxy      = proxy_;
        midnight   = midnight_;
    }

    function onSell(
        bytes32 marketId, Market memory market, uint256 sellerAssets, uint256 units, uint256, address, address, bytes memory
    )
        external returns (bytes32)
    {
        IERC20Like(market.loanToken).approve(proxy, IERC20Like(market.loanToken).balanceOf(address(this)));

        IFundFillLike(controller).midnight_fundFill(marketId, false, sellerAssets, units, units);

        return CALLBACK_SUCCESS;
    }

}

// Buys the proxy's ask and, from its own onBuy, sells into the proxy's bid before the ask's onSell runs.
contract NestedMakerBuyTaker {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;

    constructor(address midnight_) {
        midnight = midnight_;
    }

    function fund(Market memory market, address loanToken, address collateralToken, uint256 collateral)
        external
    {
        IERC20(loanToken).approve(midnight, type(uint256).max);
        IERC20(collateralToken).approve(midnight, type(uint256).max);

        IMidnightTestHarness(midnight).supplyCollateral(market, 0, collateral, address(this));
    }

    function take(Offer memory ask, uint256 askUnits, Offer memory bid, uint256 bidUnits)
        external returns (uint256, uint256)
    {
        return IMidnight(midnight).take(
            ask, "", askUnits, address(this), address(0), address(this), abi.encode(bid, bidUnits)
        );
    }

    function onBuy(bytes32, Market memory, uint256, uint256, uint256, address, bytes memory data)
        external returns (bytes32)
    {
        require(msg.sender == midnight, "NestedMakerBuyTaker/not-midnight");

        ( Offer memory bid, uint256 bidUnits ) = abi.decode(data, (Offer, uint256));

        IMidnight(midnight).take(bid, "", bidUnits, address(this), address(this), address(0), "");

        return CALLBACK_SUCCESS;
    }

}

contract MidnightMakerSellFeeTestBase is MidnightMakerTestBase {

    uint256 constant SEEDED_UNITS = 1_000_000e18;

    // Low enough that the yield floor, not minSellTick, prices the exit.
    uint16 constant SELL_YIELD = 2_00;

    function setUp() public virtual override {
        super.setUp();

        _setYields(MIN_BUY_YIELD, SELL_YIELD);
    }

    function _position() internal view returns (uint256, uint256) {
        ( uint128 credit, uint128 pendingFee, ) =
            midnight.updatePositionView(market, marketId, address(almProxy));

        return (credit, pendingFee);
    }

    function _floorAtFeePerUnit(uint256 feePerUnit) internal view returns (uint256 floor) {
        floor = MidnightLib._minSellPrice(SELL_YIELD, _timeToMaturity(), 1e18, feePerUnit);

        uint256 tickFloor = MidnightTickLib.tickToPrice(TICK_98);

        if (tickFloor > floor) floor = tickFloor;
    }

    function _firstTickAtOrAbove(uint256 price) internal pure returns (uint256 tick) {
        tick = TICK_98;

        while (MidnightTickLib.tickToPrice(tick) < price) tick += TICK_SPACING;
    }

    function _liveFeePerUnit() internal view returns (uint256) {
        return uint256(MidnightLib.MAX_CONTINUOUS_FEE) * _timeToMaturity();
    }

}

contract ForeignControllerMidnightMakerSellPendingFeeTests is MidnightMakerSellFeeTestBase {

    FeeInflatingStrategy inflatingStrategy;

    function setUp() public override {
        super.setUp();

        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);
        _seedCredit(SEEDED_UNITS);

        inflatingStrategy = new FeeInflatingStrategy(address(foreignController), address(almProxy), MIDNIGHT);

        _onboardStrategy(address(inflatingStrategy), 5_000_000e18);
    }

    function _positionFloorTick() internal view returns (uint256) {
        ( uint256 credit, uint256 pendingFee ) = _position();

        assertGt(pendingFee, 0);

        return _firstTickAtOrAbove(_floorAtFeePerUnit(pendingFee * 1e18 / credit));
    }

    function _zeroFeeFloorTick() internal view returns (uint256) {
        return _firstTickAtOrAbove(_floorAtFeePerUnit(0));
    }

    function _inflatedAsk(uint256 tick, uint256 units) internal view returns (Offer memory offer) {
        offer = _makerOffer(false, tick, uint128(units));

        offer.callback                = address(inflatingStrategy);
        offer.receiverIfMakerIsSeller = address(inflatingStrategy);
    }

    function test_makerSell_partialExitClearsAtThePositionFeeFloor() public {
        uint256 units = 400_000e18;
        uint256 tick  = _positionFloorTick();

        assertLt(tick, _zeroFeeFloorTick());

        _expectTakeRevert(
            _makerOffer(false, tick - TICK_SPACING, uint128(units)), units, "MidnightLib/fill-yield-too-high"
        );

        uint256 sellBefore         = rateLimits.getCurrentRateLimit(sellKey);
        uint256 strategySellBefore = rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy)));

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, tick, uint128(units)), units);

        assertEq(sellerAssets, _makerSellerAssets(units, tick));
        assertEq(_credit(),    SEEDED_UNITS - units);

        assertEq(rateLimits.getCurrentRateLimit(sellKey), sellBefore - sellerAssets);
        assertEq(
            rateLimits.getCurrentRateLimit(_strategySellKey(address(strategy))),
            strategySellBefore - sellerAssets
        );
    }

    function test_makerSell_donationDoesNotRelaxYieldFloor() public {
        uint256 units    = 400_000e18;
        uint256 tick     = _positionFloorTick();
        uint256 donation = units / 100;

        loanToken.mint(address(strategy), donation);

        _expectTakeRevert(
            _makerOffer(false, tick - TICK_SPACING, uint128(units)), units, "MidnightLib/fill-yield-too-high"
        );

        uint256 sellBefore = rateLimits.getCurrentRateLimit(sellKey);

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, tick, uint128(units)), units);

        assertEq(sellerAssets, _makerSellerAssets(units, tick));
        assertEq(_credit(),    SEEDED_UNITS - units);

        assertEq(loanToken.balanceOf(address(strategy)),  0);
        assertEq(rateLimits.getCurrentRateLimit(sellKey), sellBefore - sellerAssets - donation);
    }

    function test_makerSell_partialExitIgnoresAnInflatedReportedFee() public {
        uint256 units = 400_000e18;
        uint256 tick  = _positionFloorTick();

        _expectTakeRevert(_inflatedAsk(tick - TICK_SPACING, units), units, "MidnightLib/fill-yield-too-high");

        ( , uint256 sellerAssets ) = _take(_inflatedAsk(tick, units), units);

        assertEq(sellerAssets, _makerSellerAssets(units, tick));
        assertEq(_credit(),    SEEDED_UNITS - units);
    }

    function test_makerSell_fullExitClearsAtTheZeroFeeYieldFloor() public {
        uint256 units = _credit();
        uint256 tick  = _zeroFeeFloorTick();

        assertLt(_positionFloorTick(), tick);

        _expectTakeRevert(
            _makerOffer(false, tick - TICK_SPACING, uint128(units)), units, "MidnightLib/fill-yield-too-high"
        );

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, tick, uint128(units)), units);

        assertEq(sellerAssets, _makerSellerAssets(units, tick));

        assertEq(_credit(),                                  0);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    function test_makerSell_fullExitIgnoresAnInflatedReportedFee() public {
        uint256 units = _credit();
        uint256 tick  = _zeroFeeFloorTick();

        _expectTakeRevert(_inflatedAsk(tick - TICK_SPACING, units), units, "MidnightLib/fill-yield-too-high");

        _take(_inflatedAsk(tick, units), units);

        assertEq(_credit(), 0);
    }

    function testFuzz_makerSell_honestFillAtThePositionFeeFloorNeverTrips(
        uint256 units,
        uint256 ticksAbove
    )
        public
    {
        units      = bound(units,      1, SEEDED_UNITS / 2);
        ticksAbove = bound(ticksAbove, 0, 64);

        uint256 tick = _positionFloorTick() + ticksAbove * TICK_SPACING;

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, tick, uint128(units)), units);

        assertEq(sellerAssets, _makerSellerAssets(units, tick));
        assertEq(_credit(),    SEEDED_UNITS - units);
    }

}

contract ForeignControllerMidnightMakerNestedFillTests is MidnightMakerSellFeeTestBase {

    uint256 constant NESTED_UNITS = 1_000_000e18;

    NestedMakerBuyTaker nestedTaker;

    function setUp() public override {
        super.setUp();

        // Bought before the fee goes live, so the position carries none and an exit reports none.
        _seedCredit(SEEDED_UNITS);
        _setFees(0, 0, MidnightLib.MAX_CONTINUOUS_FEE);

        nestedTaker = new NestedMakerBuyTaker(MIDNIGHT);

        loanToken.mint(address(nestedTaker), 100_000_000e18);
        collateralToken.mint(address(nestedTaker), 100_000_000e18);

        nestedTaker.fund(market, address(loanToken), address(collateralToken), 10_000_000e18);
    }

    function _nestedTake(uint256 askTick) internal returns (uint256, uint256) {
        return nestedTaker.take(
            _makerOffer(false, askTick, uint128(SEEDED_UNITS)),
            SEEDED_UNITS,
            _makerOffer(true, MAKER_BUY_TICK, uint128(NESTED_UNITS)),
            NESTED_UNITS
        );
    }

    function test_sec01_nestedMakerBuyCannotLowerTheSellFloor() public {
        ( , uint256 pendingFee ) = _position();

        assertEq(pendingFee, 0);

        uint256 tick = _firstTickAtOrAbove(_floorAtFeePerUnit(0)) - TICK_SPACING;

        // A floor read from the post-fill position alone would clear this ask.
        assertGe(MidnightTickLib.tickToPrice(tick), _floorAtFeePerUnit(_liveFeePerUnit()));

        vm.expectRevert("MidnightLib/fill-yield-too-high");
        _nestedTake(tick);
    }

    function test_sec01_nestedMakerBuyClearsAtTheZeroFeeYieldFloor() public {
        uint256 tick = _firstTickAtOrAbove(_floorAtFeePerUnit(0));

        ( , uint256 sellerAssets ) = _nestedTake(tick);

        assertEq(sellerAssets, _makerSellerAssets(SEEDED_UNITS, tick));

        ( uint256 credit, uint256 pendingFee ) = _position();

        assertEq(credit,                     NESTED_UNITS);
        assertEq(pendingFee * 1e18 / credit, _liveFeePerUnit());

        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

}

contract ForeignControllerMidnightMakerRateLimitKeyTests is MidnightMakerTestBase {

    uint256 constant UNITS        = 400_000e18;
    uint256 constant SEEDED_UNITS = 1_000_000e18;

    struct Limits {
        uint256 buy;
        uint256 sell;
        uint256 redeem;
        uint256 strategyBuy;
        uint256 strategySell;
    }

    function _limits(address strategy_) internal view returns (Limits memory) {
        return Limits({
            buy          : rateLimits.getCurrentRateLimit(buyKey),
            sell         : rateLimits.getCurrentRateLimit(sellKey),
            redeem       : rateLimits.getCurrentRateLimit(redeemKey),
            strategyBuy  : rateLimits.getCurrentRateLimit(_strategyBuyKey(strategy_)),
            strategySell : rateLimits.getCurrentRateLimit(_strategySellKey(strategy_))
        });
    }

    function _assertLimits(Limits memory actual, Limits memory expected) internal pure {
        assertEq(actual.buy,          expected.buy,          "buy");
        assertEq(actual.sell,         expected.sell,         "sell");
        assertEq(actual.redeem,       expected.redeem,       "redeem");
        assertEq(actual.strategyBuy,  expected.strategyBuy,  "strategyBuy");
        assertEq(actual.strategySell, expected.strategySell, "strategySell");
    }

    function _bid(uint256 maxUnits) internal view returns (Offer memory) {
        return _makerOffer(true, MAKER_BUY_TICK, uint128(maxUnits));
    }

    function _ask(uint256 maxUnits) internal view returns (Offer memory) {
        return _makerOffer(false, TICK_98, uint128(maxUnits));
    }

    function _setStrategyKeys(address strategy_, uint256 buyMax, uint256 sellMax) internal {
        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(_strategyBuyKey(strategy_),  buyMax,  0);
        rateLimits.setRateLimitData(_strategySellKey(strategy_), sellMax, 0);
        vm.stopPrank();
    }

    function _onboardSecondMarket() internal returns (Market memory marketB, bytes32 idB) {
        marketB = market;
        marketB.maturity = market.maturity + 1 days;

        idB = harness.touchMarket(marketB);

        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(
            RateLimitHelpers.makeBytes32Key(MidnightLib.LIMIT_MIDNIGHT_BUY, idB), 5_000_000e18, 0
        );
        foreignController.setMidnightMarketConfig(
            marketB,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            MAX_CONTINUOUS_FEE_CBP,
            0,
            MAX_OFFER_SIZE
        );
        vm.stopPrank();

        vm.prank(taker);
        harness.supplyCollateral(marketB, 0, 10_000_000 * collateralUnit, taker);
    }

    function test_keys_encodingsAreTheSpecifiedHashes() public view {
        assertEq(buyKey,    keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_BUY"),    marketId)));
        assertEq(sellKey,   keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_SELL"),   marketId)));
        assertEq(redeemKey, keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_REDEEM"), marketId)));

        assertEq(
            _strategyBuyKey(address(strategy)),
            keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_STRATEGY_BUY"), address(strategy), marketId))
        );
        assertEq(
            _strategySellKey(address(strategy)),
            keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_STRATEGY_SELL"), address(strategy), marketId))
        );
    }

    function test_keys_makerBuySpendsTheStrategyBuyAndBuyKeysOnly() public {
        Limits memory expected = _limits(address(strategy));

        ( uint256 buyerAssets, ) = _take(_bid(UNITS), UNITS);

        expected.buy         -= buyerAssets;
        expected.strategyBuy -= buyerAssets;

        _assertLimits(_limits(address(strategy)), expected);
    }

    function test_keys_makerSellSpendsTheStrategySellAndSellKeysOnly() public {
        _seedCredit(SEEDED_UNITS);

        Limits memory expected = _limits(address(strategy));

        ( , uint256 sellerAssets ) = _take(_ask(UNITS), UNITS);

        expected.sell         -= sellerAssets;
        expected.strategySell -= sellerAssets;

        _assertLimits(_limits(address(strategy)), expected);
    }

    function test_keys_takesSpendTheMarketKeyOnly() public {
        Limits memory expected = _limits(address(strategy));

        expected.buy -= _seedCredit(UNITS);

        _assertLimits(_limits(address(strategy)), expected);

        expected.sell -= _sell(_offer(true, TICK_99, uint128(UNITS)), UNITS, 1);

        _assertLimits(_limits(address(strategy)), expected);
    }

    function test_keys_redeemSpendsTheRedeemKeyOnly() public {
        _seedCredit(UNITS);
        _repay(UNITS);

        Limits memory expected = _limits(address(strategy));

        expected.redeem -= _redeem(UNITS, 1);

        _assertLimits(_limits(address(strategy)), expected);
    }

    function test_keys_takesRedeemsAndMakerFillsSettleTogether() public {
        Limits memory expected = _limits(address(strategy));

        uint256 proxyBalance = _proxyBalance();

        uint256 takeBuySpend = _seedCredit(SEEDED_UNITS);
        _assertSettled();

        _repay(UNITS);

        ( uint256 makerBuyAssets, ) = _take(_bid(UNITS), UNITS);
        _assertSettled();

        ( , uint256 makerSellAssets ) = _take(_ask(UNITS), UNITS);
        _assertSettled();

        uint256 takeSellProceeds = _sell(_offer(true, TICK_99, uint128(UNITS)), UNITS, 1);
        _assertSettled();

        uint256 redeemed = _redeem(UNITS, 1);
        _assertSettled();

        assertEq(
            _proxyBalance(),
            proxyBalance - takeBuySpend - makerBuyAssets + makerSellAssets + takeSellProceeds + redeemed
        );

        assertEq(_credit(),                                  SEEDED_UNITS - 2 * UNITS);
        assertEq(midnight.debt(marketId, address(almProxy)), 0);

        expected.buy          -= takeBuySpend + makerBuyAssets;
        expected.sell         -= makerSellAssets + takeSellProceeds;
        expected.redeem       -= redeemed;
        expected.strategyBuy  -= makerBuyAssets;
        expected.strategySell -= makerSellAssets;

        _assertLimits(_limits(address(strategy)), expected);
    }

    function _assertSettled() internal view {
        assertEq(loanToken.balanceOf(address(takeBuffer)), 0);
        assertEq(loanToken.balanceOf(address(strategy)),   0);

        assertEq(loanToken.allowance(address(takeBuffer), address(almProxy)), type(uint256).max);
        assertEq(loanToken.allowance(address(takeBuffer), MIDNIGHT),          type(uint256).max);
        assertEq(loanToken.allowance(address(almProxy),   MIDNIGHT),          0);
    }

    function test_keys_makerBuysAndTakeBuysShareTheBuyKey() public {
        uint256 headroom = 1_000e18;

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, _makerBuyerAssets(UNITS, MAKER_BUY_TICK) + headroom, 0);

        _take(_bid(UNITS), UNITS);

        assertEq(rateLimits.getCurrentRateLimit(buyKey), headroom);

        uint256 maxAssetsIn = _proxyBalance();

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        _buy(_offer(false, TICK_98, uint128(2 * headroom)), 2 * headroom, maxAssetsIn);

        _buy(_offer(false, TICK_98, uint128(headroom)), headroom, maxAssetsIn);
    }

    function test_keys_makerSellsAndTakeSellsShareTheSellKey() public {
        _seedCredit(SEEDED_UNITS);

        uint256 headroom = 1_000e18;

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(sellKey, _makerSellerAssets(UNITS, TICK_98) + headroom, 0);

        _take(_ask(UNITS), UNITS);

        assertEq(rateLimits.getCurrentRateLimit(sellKey), headroom);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        _sell(_offer(true, TICK_99, uint128(2 * headroom)), 2 * headroom, 1);

        _sell(_offer(true, TICK_99, uint128(headroom)), headroom, 1);
    }

    function test_keys_unsetStrategyKeyRevertsPerDirection() public {
        _seedCredit(SEEDED_UNITS);

        _setStrategyKeys(address(strategy), 0, 5_000_000e18);

        _expectTakeRevert(_bid(SEEDED_UNITS), UNITS, "RateLimits/zero-maxAmount");
        _take(_ask(SEEDED_UNITS), UNITS);

        _setStrategyKeys(address(strategy), 5_000_000e18, 0);

        _expectTakeRevert(_ask(SEEDED_UNITS), UNITS, "RateLimits/zero-maxAmount");
        _take(_bid(SEEDED_UNITS), UNITS);
    }

    function test_keys_buyKeyCannotFundASell() public {
        _seedCredit(SEEDED_UNITS);

        _setStrategyKeys(address(strategy), 5_000_000e18, 0);

        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _expectTakeRevert(_ask(UNITS), UNITS, "RateLimits/zero-maxAmount");

        assertEq(rateLimits.getCurrentRateLimit(_strategyBuyKey(address(strategy))), 5_000_000e18);
    }

    function test_keys_marketAKeyCannotFundMarketB() public {
        ( Market memory marketB, bytes32 idB ) = _onboardSecondMarket();

        bytes32 strategyBuyKeyB = RateLimitHelpers.makeAddressBytes32Key(
            MidnightLib.LIMIT_MIDNIGHT_STRATEGY_BUY, address(strategy), idB
        );

        Offer memory bidB = _bid(UNITS);
        bidB.market = marketB;

        assertFalse(foreignController.midnight_isCallbackAllowed(idB, address(strategy), true));

        _expectTakeRevert(bidB, UNITS, "RateLimits/zero-maxAmount");

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(strategyBuyKeyB, 5_000_000e18, 0);

        assertTrue(foreignController.midnight_isCallbackAllowed(idB, address(strategy), true));

        ( uint256 buyerAssets, ) = _take(bidB, UNITS);

        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKeyB),                     5_000_000e18 - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(_strategyBuyKey(address(strategy))), 5_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),                              5_000_000e18);
    }

    function test_keys_twoStrategiesAreMeteredIndependently() public {
        MirrorFundingStrategy other = new MirrorFundingStrategy(
            MIDNIGHT, address(almProxy), address(foreignController)
        );

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightStrategy(address(other), true);

        _setStrategyKeys(address(other), 2_000_000e18, 2_000_000e18);

        Offer memory otherBid = _bid(SEEDED_UNITS);
        otherBid.callback = address(other);

        Limits memory expected      = _limits(address(strategy));
        Limits memory otherExpected = _limits(address(other));

        ( uint256 assets      , ) = _take(_bid(SEEDED_UNITS), 300_000e18);
        ( uint256 otherAssets , ) = _take(otherBid,           200_000e18);

        expected.buy         -= assets + otherAssets;
        expected.strategyBuy -= assets;

        otherExpected.buy         -= assets + otherAssets;
        otherExpected.strategyBuy -= otherAssets;

        _assertLimits(_limits(address(strategy)), expected);
        _assertLimits(_limits(address(other)),    otherExpected);
    }

    function test_keys_disablingTheStrategyClosesEveryMarket() public {
        _seedCredit(SEEDED_UNITS);

        ( Market memory marketB, bytes32 idB ) = _onboardSecondMarket();

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(
            RateLimitHelpers.makeAddressBytes32Key(
                MidnightLib.LIMIT_MIDNIGHT_STRATEGY_BUY, address(strategy), idB
            ),
            5_000_000e18,
            0
        );

        Offer memory bidB = _bid(UNITS);
        bidB.market = marketB;

        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));
        assertTrue(foreignController.midnight_isCallbackAllowed(idB,      address(strategy), true));

        _disableMidnightStrategy(address(strategy));

        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));
        assertFalse(foreignController.midnight_isCallbackAllowed(idB,      address(strategy), true));

        Limits memory before = _limits(address(strategy));

        _expectTakeRevert(_bid(SEEDED_UNITS), UNITS, "FC/strategy-not-enabled");
        _expectTakeRevert(_ask(SEEDED_UNITS), UNITS, "FC/strategy-not-enabled");
        _expectTakeRevert(bidB,               UNITS, "FC/strategy-not-enabled");

        vm.prank(address(strategy));
        vm.expectRevert("FC/strategy-not-enabled");
        foreignController.midnight_fundFill(marketId, true, 1_000e18, 1_000_000e18, 0);

        _assertLimits(_limits(address(strategy)), before);
    }

    function test_keys_zeroingTheStrategyKeysOffboardsAndFlipsTheView() public {
        _seedCredit(SEEDED_UNITS);

        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _take(_bid(UNITS), UNITS);
        _take(_ask(UNITS), UNITS);

        _setStrategyKeys(address(strategy), 0, 0);

        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _expectTakeRevert(_bid(SEEDED_UNITS), 1_000e18, "RateLimits/zero-maxAmount");
        _expectTakeRevert(_ask(SEEDED_UNITS), 1_000e18, "RateLimits/zero-maxAmount");
    }

}

contract ForeignControllerMidnightMakerUnlimitedStrategyKeyTests is MidnightMakerTestBase {

    uint256 constant UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setUnlimitedRateLimitData(_strategyBuyKey(address(strategy)));
        rateLimits.setUnlimitedRateLimitData(_strategySellKey(address(strategy)));
        vm.stopPrank();

        _seedCredit(UNITS);
    }

    function _assertUnlimited(bytes32 key) internal view {
        IRateLimits.RateLimitData memory data = rateLimits.getRateLimitData(key);

        assertEq(data.maxAmount,                  type(uint256).max);
        assertEq(data.lastAmount,                 type(uint256).max);
        assertEq(rateLimits.getCurrentRateLimit(key), type(uint256).max);
    }

    function test_unlimitedStrategyKey_countsAsOnboarded() public view {
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));
    }

    function test_unlimitedStrategyKey_tracksNoSpendAndLeavesTheMarketKeyBinding() public {
        uint256 lastUpdated = rateLimits.getRateLimitData(_strategyBuyKey(address(strategy))).lastUpdated;

        vm.warp(block.timestamp + 1 hours);

        uint256 buyBefore  = rateLimits.getCurrentRateLimit(buyKey);
        uint256 sellBefore = rateLimits.getCurrentRateLimit(sellKey);

        ( uint256 buyerAssets, )  = _take(_makerOffer(true,  MAKER_BUY_TICK, uint128(UNITS)), UNITS);
        ( , uint256 sellerAssets) = _take(_makerOffer(false, TICK_98,        uint128(UNITS)), UNITS);

        _assertUnlimited(_strategyBuyKey(address(strategy)));
        _assertUnlimited(_strategySellKey(address(strategy)));

        assertEq(rateLimits.getRateLimitData(_strategyBuyKey(address(strategy))).lastUpdated, lastUpdated);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),  buyBefore  - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(sellKey), sellBefore - sellerAssets);

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(buyKey, 1_000e18, 0);

        vm.prank(address(strategy));
        vm.expectRevert("RateLimits/rate-limit-exceeded");
        foreignController.midnight_fundFill(marketId, true, 1_000e18 + 1, 1_000_000e18, 0);
    }

}

contract ForeignControllerMidnightMakerZeroUnitTakeTests is MidnightMakerTestBase {

    uint256 constant UNITS = 1_000_000e18;

    function setUp() public override {
        super.setUp();

        _seedCredit(UNITS);
    }

    function test_zeroUnitTake_makerBuyRevertsZeroAssets() public {
        vm.expectCall(
            address(foreignController),
            abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector, marketId, true, 0, 0)
        );
        _expectTakeRevert(_makerOffer(true, MAKER_BUY_TICK, uint128(UNITS)), 0, "MidnightLib/zero-assets");
    }

    function test_zeroUnitTake_makerSellRevertsZeroAssets() public {
        vm.expectCall(
            address(foreignController),
            abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector, marketId, false, 0, 0)
        );
        _expectTakeRevert(_makerOffer(false, TICK_98, uint128(UNITS)), 0, "MidnightLib/zero-assets");
    }

    // Holds because these offers cap maxUnits below type(uint128).max, the consumed amount a cancel sets.
    function test_zeroUnitTake_isRefusedAfterAGroupCancel() public {
        vm.startPrank(ALM_RELAYER);
        foreignController.cancelMidnightOfferGroup(BUY_GROUP);
        foreignController.cancelMidnightOfferGroup(SELL_GROUP);
        vm.stopPrank();

        _expectTakeRevert(
            _makerOffer(true, MAKER_BUY_TICK, uint128(UNITS)), 0, abi.encodeWithSignature("ConsumedUnits()")
        );
        _expectTakeRevert(
            _makerOffer(false, TICK_98, uint128(UNITS)), 0, abi.encodeWithSignature("ConsumedUnits()")
        );
    }

}
// Same freeze contract as the periphery ratifier: a frozen ratifier refuses every offer.
contract FreezableRatifier {

    error RatifierFrozen();

    bool public frozen;

    function setFrozen(bool frozen_) external {
        frozen = frozen_;
    }

    function isRatified(Offer memory, bytes memory, address) external view returns (bytes32) {
        if (frozen) revert RatifierFrozen();

        return keccak256("morpho.midnight.callbackSuccess");
    }

}

contract ForeignControllerMidnightMakerRatifierFreezeTests is MidnightMakerTestBase {

    uint256 constant UNITS = 400_000e18;

    FreezableRatifier freezableRatifier;

    function setUp() public override {
        super.setUp();

        freezableRatifier = new FreezableRatifier();

        vm.prank(GROVE_EXECUTOR);
        foreignController.setMidnightRatifierAuthorization(address(freezableRatifier), true);

        _seedCredit(1_000_000e18);
    }

    function _restingOffer(bool buy) internal returns (Offer memory offer) {
        offer = _makerOffer(buy, buy ? MAKER_BUY_TICK : TICK_98, uint128(2 * UNITS));

        offer.ratifier = address(freezableRatifier);

        _take(offer, PROBE_UNITS);
    }

    function test_ratifierFreeze_stopsBothDirections() public {
        Offer memory bid = _restingOffer(true);
        Offer memory ask = _restingOffer(false);

        freezableRatifier.setFrozen(true);

        _expectTakeRevert(bid, UNITS, abi.encodeWithSignature("RatifierFrozen()"));
        _expectTakeRevert(ask, UNITS, abi.encodeWithSignature("RatifierFrozen()"));

        // Nothing on the host changed, so the ratifier alone is what stops the fills.
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertTrue(foreignController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        freezableRatifier.setFrozen(false);

        _take(bid, UNITS);
        _take(ask, UNITS);
    }

    function test_ratifierFreeze_leavesTheTakerPathWorking() public {
        freezableRatifier.setFrozen(true);

        assertGt(_seedCredit(UNITS), 0);
        assertGt(_sell(_offer(true, TICK_99, uint128(UNITS)), UNITS, 1), 0);
    }

}

interface IJitControllerLike {
    function withdrawAave(address aToken, uint256 amount) external returns (uint256);
    function withdrawERC4626(address token, uint256 amount, uint256 maxSharesIn) external returns (uint256);
}

// Phase 3 shape: holds RELAYER and sources each buy fill from a vault just in time.
contract JitVaultFundingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;
    address public immutable controller;
    address public immutable vault;

    constructor(address midnight_, address proxy_, address controller_, address vault_) {
        midnight   = midnight_;
        proxy      = proxy_;
        controller = controller_;
        vault      = vault_;
    }

    function onBuy(
        bytes32 marketId,
        Market  memory market,
        uint256 buyerAssets,
        uint256 units,
        uint256 pendingFeeIncrease,
        address buyer,
        bytes   memory
    )
        external returns (bytes32)
    {
        require(msg.sender == midnight, "JitVaultFundingStrategy/not-midnight");
        require(buyer      == proxy,    "JitVaultFundingStrategy/buyer-not-proxy");

        IJitControllerLike(controller).withdrawERC4626(
            vault, buyerAssets, IERC4626(vault).previewWithdraw(buyerAssets)
        );

        IFundFillLike(controller).midnight_fundFill(
            marketId, true, buyerAssets, units, pendingFeeIncrease
        );

        IERC20Like(market.loanToken).approve(midnight, buyerAssets);

        return CALLBACK_SUCCESS;
    }

}

contract ForeignControllerMidnightMakerJitSourcingTests is MidnightMakerTestBase {

    uint256 constant UNITS = 1_000_000e18;

    ERC4626Mock             vault;
    JitVaultFundingStrategy jitStrategy;

    bytes32 vaultWithdrawKey;

    function setUp() public override {
        super.setUp();

        vault = new ERC4626Mock(address(loanToken));

        jitStrategy = new JitVaultFundingStrategy(
            MIDNIGHT, address(almProxy), address(foreignController), address(vault)
        );

        vaultWithdrawKey = RateLimitHelpers.makeAssetKey(ERC4626Lib.LIMIT_4626_WITHDRAW, address(vault));

        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(
            RateLimitHelpers.makeAddressAddressKey(
                ERC4626Lib.LIMIT_4626_DEPOSIT, address(loanToken), address(vault)
            ),
            type(uint256).max,
            0
        );
        rateLimits.setRateLimitData(vaultWithdrawKey, 5_000_000e18, 0);
        foreignController.setMaxExchangeRate(address(vault), 1, 1);
        vm.stopPrank();

        uint256 idle = loanToken.balanceOf(address(almProxy));

        vm.prank(ALM_RELAYER);
        foreignController.depositERC4626(address(vault), idle, idle);

        assertEq(loanToken.balanceOf(address(almProxy)), 0);

        _onboardStrategy(address(jitStrategy), 5_000_000e18);
    }

    function _jitBid() internal view returns (Offer memory offer) {
        offer = _makerOffer(true, MAKER_BUY_TICK, uint128(UNITS));

        offer.callback = address(jitStrategy);
    }

    function _grantRelayer() internal {
        bytes32 relayerRole = foreignController.RELAYER();

        vm.prank(GROVE_EXECUTOR);
        foreignController.grantRole(relayerRole, address(jitStrategy));
    }

    function test_jit_fillsAMakerBuyFromTheVault() public {
        _grantRelayer();

        uint256 sharesBefore = vault.balanceOf(address(almProxy));

        ( uint256 buyerAssets, ) = _take(_jitBid(), UNITS);

        assertEq(buyerAssets, _makerBuyerAssets(UNITS, MAKER_BUY_TICK));
        assertEq(_credit(),   UNITS);

        assertEq(vault.balanceOf(address(almProxy)),     sharesBefore - buyerAssets);
        assertEq(loanToken.balanceOf(address(almProxy)), 0);

        assertEq(loanToken.balanceOf(address(jitStrategy)),           0);
        assertEq(loanToken.allowance(address(jitStrategy), MIDNIGHT), 0);

        assertEq(rateLimits.getCurrentRateLimit(vaultWithdrawKey), 5_000_000e18 - buyerAssets);
        assertEq(
            rateLimits.getCurrentRateLimit(_strategyBuyKey(address(jitStrategy))),
            5_000_000e18 - buyerAssets
        );
        assertEq(rateLimits.getCurrentRateLimit(buyKey), 5_000_000e18 - buyerAssets);
    }

    function test_jit_dustFillRevertsZeroAssets() public {
        _grantRelayer();

        assertEq(_makerBuyerAssets(1, MAKER_BUY_TICK), 0);

        vm.expectCall(
            address(foreignController),
            abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector, marketId, true, 0, 1)
        );
        _expectTakeRevert(_jitBid(), 1, "MidnightLib/zero-assets");
    }

    function test_jit_needsTheRelayerRole() public {
        _expectTakeRevert(
            _jitBid(),
            UNITS,
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)",
                address(jitStrategy),
                foreignController.RELAYER()
            )
        );
    }

    function test_jit_isBoundByTheVaultWithdrawKey() public {
        _grantRelayer();

        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(vaultWithdrawKey, _makerBuyerAssets(UNITS, MAKER_BUY_TICK) - 1, 0);

        _expectTakeRevert(_jitBid(), UNITS, "RateLimits/rate-limit-exceeded");
    }

}

// Same shape as the vault strategy, sourcing from the live Aave V3 USDC reserve instead.
contract JitAaveFundingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;
    address public immutable controller;
    address public immutable aToken;

    constructor(address midnight_, address proxy_, address controller_, address aToken_) {
        midnight   = midnight_;
        proxy      = proxy_;
        controller = controller_;
        aToken     = aToken_;
    }

    function onBuy(
        bytes32 marketId,
        Market  memory market,
        uint256 buyerAssets,
        uint256 units,
        uint256 pendingFeeIncrease,
        address buyer,
        bytes   memory
    )
        external returns (bytes32)
    {
        require(msg.sender == midnight, "JitAaveFundingStrategy/not-midnight");
        require(buyer      == proxy,    "JitAaveFundingStrategy/buyer-not-proxy");

        IJitControllerLike(controller).withdrawAave(aToken, buyerAssets);

        IFundFillLike(controller).midnight_fundFill(
            marketId, true, buyerAssets, units, pendingFeeIncrease
        );

        IERC20Like(market.loanToken).approve(midnight, buyerAssets);

        return CALLBACK_SUCCESS;
    }

}

interface IUSDCLike {
    function configureMinter(address minter, uint256 minterAllowedAmount) external returns (bool);
    function masterMinter() external view returns (address);
}

contract ForeignControllerMidnightMakerAaveJitSourcingTests is MidnightMakerTestBase {

    address constant AAVE_POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;

    uint256 constant UNITS = 1_000_000e6;

    address                aToken;
    JitAaveFundingStrategy jitStrategy;

    bytes32 aaveWithdrawKey;

    function _loanTokenDecimals() internal pure override returns (uint8) { return 6; }

    // The market lends real USDC so the sourcing leg can hit the live Aave reserve; the base mints it.
    function _newLoanToken() internal override returns (MockERC20) {
        vm.prank(IUSDCLike(USDC_BASE).masterMinter());
        IUSDCLike(USDC_BASE).configureMinter(address(this), type(uint256).max);

        return MockERC20(USDC_BASE);
    }

    function setUp() public override {
        super.setUp();

        aToken = IAavePool(AAVE_POOL).getReserveData(USDC_BASE).aTokenAddress;

        jitStrategy = new JitAaveFundingStrategy(
            MIDNIGHT, address(almProxy), address(foreignController), aToken
        );

        aaveWithdrawKey = RateLimitHelpers.makeAddressAddressKey(
            AaveLib.LIMIT_AAVE_WITHDRAW, AAVE_POOL, aToken
        );

        vm.startPrank(GROVE_EXECUTOR);
        rateLimits.setUnlimitedRateLimitData(
            RateLimitHelpers.makeAddressAddressAddressKey(
                AaveLib.LIMIT_AAVE_DEPOSIT, USDC_BASE, AAVE_POOL, aToken
            )
        );
        rateLimits.setRateLimitData(aaveWithdrawKey, 5_000_000e6, 0);
        foreignController.setMaxSlippage(aToken, 1e18 - 1e4);
        vm.stopPrank();

        uint256 idle = loanToken.balanceOf(address(almProxy));

        vm.prank(ALM_RELAYER);
        foreignController.depositAave(aToken, idle);

        assertEq(loanToken.balanceOf(address(almProxy)), 0);

        _onboardStrategy(address(jitStrategy), 5_000_000e6);

        bytes32 relayerRole = foreignController.RELAYER();

        vm.prank(GROVE_EXECUTOR);
        foreignController.grantRole(relayerRole, address(jitStrategy));
    }

    function _jitBid() internal view returns (Offer memory offer) {
        offer = _makerOffer(true, MAKER_BUY_TICK, uint128(UNITS));

        offer.callback = address(jitStrategy);
    }

    function test_jitAave_fillsAMakerBuyFromTheLiveReserve() public {
        uint256 aTokensBefore = IERC20Like(aToken).balanceOf(address(almProxy));
        uint256 buyBefore     = rateLimits.getCurrentRateLimit(buyKey);

        ( uint256 buyerAssets, ) = _take(_jitBid(), UNITS);

        assertEq(buyerAssets, _makerBuyerAssets(UNITS, MAKER_BUY_TICK));
        assertGt(buyerAssets, 0);
        assertEq(_credit(),   UNITS);

        assertApproxEqAbs(IERC20Like(aToken).balanceOf(address(almProxy)), aTokensBefore - buyerAssets, 2);
        assertEq(loanToken.balanceOf(address(almProxy)), 0);

        assertEq(loanToken.balanceOf(address(jitStrategy)),           0);
        assertEq(loanToken.allowance(address(jitStrategy), MIDNIGHT), 0);

        assertEq(rateLimits.getCurrentRateLimit(aaveWithdrawKey), 5_000_000e6 - buyerAssets);
        assertEq(
            rateLimits.getCurrentRateLimit(_strategyBuyKey(address(jitStrategy))),
            5_000_000e6 - buyerAssets
        );
        assertEq(rateLimits.getCurrentRateLimit(buyKey), buyBefore - buyerAssets);
    }

    function test_jitAave_dustFillRevertsInSourcing() public {
        assertEq(_makerBuyerAssets(1, MAKER_BUY_TICK), 0);

        vm.expectCall(address(foreignController), abi.encodeWithSelector(IFundFillLike.midnight_fundFill.selector), 0);
        _expectTakeRevert(_jitBid(), 1, abi.encodeWithSignature("InvalidAmount()"));
    }

    function test_jitAave_isBoundByTheAaveWithdrawKey() public {
        vm.prank(GROVE_EXECUTOR);
        rateLimits.setRateLimitData(aaveWithdrawKey, _makerBuyerAssets(UNITS, MAKER_BUY_TICK) - 1, 0);

        _expectTakeRevert(_jitBid(), UNITS, "RateLimits/rate-limit-exceeded");
    }

    function test_jitAave_needsTheRelayerRole() public {
        bytes32 relayerRole = foreignController.RELAYER();

        vm.prank(ALM_FREEZER);
        foreignController.removeRelayer(address(jitStrategy));

        _expectTakeRevert(
            _jitBid(),
            UNITS,
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", address(jitStrategy), relayerRole
            )
        );
    }

}
