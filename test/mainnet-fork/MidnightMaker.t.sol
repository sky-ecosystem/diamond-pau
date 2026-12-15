// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IERC20 } from "../../lib/forge-std/src/interfaces/IERC20.sol";

import { IERC20 as IERC20OZ } from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 }          from "../../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

import { Ethereum as GroveEthereum } from "../../lib/grove-address-registry/src/Ethereum.sol";

import { IMidnightController } from "../../src/facets/midnight/IMidnightController.sol";

import { IMidnightFacet } from "../../src/facets/midnight/IMidnightFacet.sol";

import { Market, Offer } from "../../src/facets/midnight/MidnightInterfaces.sol";

import { MAX_TICK, MidnightTickLib } from "../../src/facets/midnight/MidnightTickLib.sol";

import { MidnightUtils } from "../../src/facets/midnight/MidnightUtils.sol";

import { Midnight_TestBase } from "./Midnight.t.sol";

interface IOnBuyLike {

    function onBuy(
        bytes32 id,
        Market  memory market,
        uint256 buyerAssets,
        uint256 units,
        uint256 pendingFeeIncrease,
        address buyer,
        bytes   memory data
    ) external returns (bytes32);

}

interface IOnSellLike {

    function onSell(
        bytes32 id,
        Market  memory market,
        uint256 sellerAssets,
        uint256 units,
        uint256 pendingFeeDecrease,
        address seller,
        address receiver,
        bytes   memory data
    ) external returns (bytes32);

}

// Takers call the singleton directly; on a maker fill `Midnight.take` calls the strategy, which
// calls `midnight_fundFill`, so our code still runs.
interface ITakeLike {

    function take(
        Offer memory offer,
        bytes memory ratifierData,
        uint256 units,
        address taker,
        address receiverIfTakerIsSeller,
        address takerCallback,
        bytes memory takerCallbackData
    ) external returns (uint256 buyerAssets, uint256 sellerAssets);

}

// Stand-in for the audited funding strategy, which lives outside this repo. It mirrors that
// contract's caller and party checks, so a fill it settles is one the real strategy would settle.
contract MockFundingStrategy {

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
        bytes32         marketId,
        Market   memory market,
        uint256         buyerAssets,
        uint256         units,
        uint256         pendingFeeIncrease,
        address         buyer,
        bytes    memory
    )
        external
        returns (bytes32)
    {
        require(msg.sender == midnight, "MockFundingStrategy/not-midnight");
        require(buyer      == proxy,    "MockFundingStrategy/buyer-not-proxy");

        IMidnightController(controller).midnight_fundFill({
            marketId   : marketId,
            buy        : true,
            assets     : buyerAssets,
            units      : units,
            pendingFee : pendingFeeIncrease
        });

        SafeERC20.forceApprove(IERC20OZ(market.loanToken), midnight, buyerAssets);

        return CALLBACK_SUCCESS;
    }

    function onSell(
        bytes32       marketId,
        Market memory market,
        uint256       sellerAssets,
        uint256       units,
        uint256       pendingFeeDecrease,
        address       seller,
        address       receiver,
        bytes  memory
    )
        external
        returns (bytes32)
    {
        require(msg.sender == midnight,      "MockFundingStrategy/not-midnight");
        require(seller     == proxy,         "MockFundingStrategy/seller-not-proxy");
        require(receiver   == address(this), "MockFundingStrategy/receiver-not-strategy");

        IERC20OZ loanToken = IERC20OZ(market.loanToken);

        SafeERC20.forceApprove(loanToken, proxy, loanToken.balanceOf(address(this)));

        IMidnightController(controller).midnight_fundFill({
            marketId   : marketId,
            buy        : false,
            assets     : sellerAssets,
            units      : units,
            pendingFee : pendingFeeDecrease
        });

        return CALLBACK_SUCCESS;
    }

}

abstract contract Midnight_Maker_TestBase is Midnight_TestBase {

    bytes32 internal constant BUY_GROUP  = keccak256("grove.midnight.buy");
    bytes32 internal constant SELL_GROUP = keccak256("grove.midnight.sell");

    uint256 internal constant MAX_OFFER_WINDOW = 1 days;

    // Below both buy bounds at any live fee up to the configured ceiling.
    uint16 internal constant MAKER_BUY_TICK  = TICK_98;
    uint16 internal constant MAKER_SELL_TICK = TICK_99;

    MockFundingStrategy internal strategy;

    bytes32 internal strategyBuyKey;
    bytes32 internal strategySellKey;

    uint256 internal maxMakeOfferSize;

    function setUp() public virtual override {
        super.setUp();

        strategy = new MockFundingStrategy(MIDNIGHT, address(almProxy), address(mainnetController));

        maxMakeOfferSize = 2 * seedUnits;

        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setRatifierAuthorization(SETTER_RATIFIER, true);

        _setMakeOfferSize(maxMakeOfferSize);

        ( strategyBuyKey, strategySellKey ) = _onboardStrategy(address(strategy));

        vm.label(address(strategy), "MockFundingStrategy");
    }

    function _onboardStrategy(address strategy_)
        internal
        returns (bytes32 buyKey_, bytes32 sellKey_)
    {
        buyKey_  = mainnetController.midnight_getStrategyBuyRateLimitKey(strategy_, marketId);
        sellKey_ = mainnetController.midnight_getStrategySellRateLimitKey(strategy_, marketId);

        vm.startPrank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setStrategy(strategy_, true);
        rateLimits.setRateLimitData(buyKey_,  rateLimit, rateLimit / 1 days);
        rateLimits.setRateLimitData(sellKey_, rateLimit, rateLimit / 1 days);
        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** Maker helpers                                                                          ***/
    /**********************************************************************************************/

    function _makerOffer(bool buy, uint256 tick, uint256 maxUnits)
        internal
        returns (Offer memory offer)
    {
        return _makerOffer(
            market, address(strategy), buy, tick, maxUnits, buy ? BUY_GROUP : SELL_GROUP
        );
    }

    function _makerOffer(
        Market  memory market_,
        address        callback,
        bool           buy,
        uint256        tick,
        uint256        maxUnits,
        bytes32        group
    )
        internal
        returns (Offer memory offer)
    {
        offer = Offer({
            market                  : market_,
            buy                     : buy,
            maker                   : address(almProxy),
            start                   : block.timestamp,
            expiry                  : block.timestamp + MAX_OFFER_WINDOW,
            tick                    : tick,
            group                   : group,
            callback                : callback,
            callbackData            : new bytes(0),
            receiverIfMakerIsSeller : buy ? address(0) : callback,
            ratifier                : SETTER_RATIFIER,
            reduceOnly              : !buy,
            maxUnits                : uint128(maxUnits),
            maxAssets               : 0,
            continuousFeeCap        : MidnightUtils.continuousFeePerSecond(MAX_CONTINUOUS_FEE_CBPS)
        });

        _ratify(offer);
    }

    // The collateralized maker EOA the base fixture funds, so it can both buy and sell units.
    function _take(Offer memory offer, uint256 units)
        internal
        returns (uint256 buyerAssets, uint256 sellerAssets)
    {
        vm.prank(maker);
        return ITakeLike(MIDNIGHT).take(
            offer,
            _ratifierData(offer),
            units,
            maker,
            offer.buy ? maker : address(0),
            address(0),
            new bytes(0)
        );
    }

    // Lowest accessible tick whose price is at least `price`; the curve is monotone in the tick.
    function _tickAtOrAbove(uint256 price) internal pure returns (uint256) {
        uint256 low  = 0;
        uint256 high = MAX_TICK / TICK_SPACING;

        while (low < high) {
            uint256 mid = (low + high) / 2;

            if (MidnightTickLib.tickToPrice(mid * TICK_SPACING) >= price) high = mid;
            else low = mid + 1;
        }

        return low * TICK_SPACING;
    }

    // Highest accessible tick whose price is strictly below `price`, stepping over flat runs.
    function _tickBelow(uint256 price) internal pure returns (uint256 tick) {
        tick = _tickAtOrAbove(price);

        while (MidnightTickLib.tickToPrice(tick) >= price) tick -= TICK_SPACING;
    }

    function _takeExpectRevert(Offer memory offer, uint256 units, bytes memory reason) internal {
        vm.prank(maker);
        vm.expectRevert(reason);
        ITakeLike(MIDNIGHT).take(
            offer,
            _ratifierData(offer),
            units,
            maker,
            offer.buy ? maker : address(0),
            address(0),
            new bytes(0)
        );
    }

}

contract MainnetController_MidnightMaker_Lifecycle_Tests is Midnight_Maker_TestBase {

    function test_makerLifecycle() external {
        _seedCredit();

        uint256 units = seedUnits / 2;

        /*** Exit leg ***/

        uint256 creditBefore  = _credit();
        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        uint256 buyLimitBefore = rateLimits.getCurrentRateLimit(buyKey);

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, units);

        ( uint256 buyerAssets, uint256 sellerAssets ) = _take(sell, units);

        assertEq(sellerAssets, _makerSellerAssets(units, MAKER_SELL_TICK));
        assertEq(buyerAssets,  _buyerAssets(units, MAKER_SELL_TICK));

        assertEq(_credit(),                            creditBefore - units);
        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore + sellerAssets);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - sellerAssets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - sellerAssets);

        // The exit leg debits its own meters and puts nothing back on the entry side.
        assertEq(rateLimits.getCurrentRateLimit(buyKey),         buyLimitBefore);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), rateLimit);

        assertEq(midnight.consumed(address(almProxy), SELL_GROUP), units);

        uint256 exitAssets = sellerAssets;

        /*** Entry leg ***/

        creditBefore  = _credit();
        balanceBefore = loanToken.balanceOf(address(almProxy));

        buyLimitBefore = rateLimits.getCurrentRateLimit(buyKey);

        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, units);

        ( buyerAssets, sellerAssets ) = _take(buy, units);

        assertEq(buyerAssets,  _makerBuyerAssets(units, MAKER_BUY_TICK));
        assertEq(sellerAssets, _sellerAssets(units, MAKER_BUY_TICK));

        assertEq(_credit(),                              creditBefore + units);
        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore - buyerAssets);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),          buyLimitBefore - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey),  rateLimit - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - exitAssets);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), units);

        /*** Strategy conduit ***/

        assertEq(loanToken.balanceOf(address(strategy)),                   0);
        assertEq(loanToken.allowance(address(strategy), MIDNIGHT),         0);
        assertEq(loanToken.allowance(address(strategy), address(almProxy)), 0);

        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    // Pins onBuy's argument order against deployed bytecode. The fee argument is zero here, so a
    // swap with units would otherwise surface only as a zero-unit fundFill.
    function test_makerBuy_onBuyArgumentsArePinned() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        uint256 units = seedUnits / 2;

        vm.expectCall(
            address(strategy),
            abi.encodeCall(
                IOnBuyLike.onBuy,
                (
                    marketId,
                    market,
                    _makerBuyerAssets(units, MAKER_BUY_TICK),
                    units,
                    uint256(0),
                    address(almProxy),
                    new bytes(0)
                )
            )
        );

        _take(buy, units);
    }

    // Same pin on the exit side, where the receiver argument sits between seller and data.
    function test_makerSell_onSellArgumentsArePinned() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        uint256 units = seedUnits / 2;

        vm.expectCall(
            address(strategy),
            abi.encodeCall(
                IOnSellLike.onSell,
                (
                    marketId,
                    market,
                    _makerSellerAssets(units, MAKER_SELL_TICK),
                    units,
                    uint256(0),
                    address(almProxy),
                    address(strategy),
                    new bytes(0)
                )
            )
        );

        _take(sell, units);
    }

    function test_makerBuy_partialFill() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        uint256 units = seedUnits / 4;

        ( uint256 buyerAssets, ) = _take(buy, units);

        assertEq(_credit(), units);

        assertEq(rateLimits.getCurrentRateLimit(buyKey), rateLimit - buyerAssets);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), units);

        ( uint256 moreAssets, ) = _take(buy, units);

        assertEq(_credit(), 2 * units);

        assertEq(
            rateLimits.getCurrentRateLimit(buyKey),
            rateLimit - buyerAssets - moreAssets
        );

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), 2 * units);
    }

    function test_makerBuy_yieldBoundUsesTheLiveFee() external {
        uint256 ceilingBound = MidnightUtils.maxBuyPrice(
            MIN_BUY_YIELD,
            _timeToMaturity(),
            MidnightUtils.continuousFeePerSecond(MAX_CONTINUOUS_FEE_CBPS)
        );
        uint256 liveBound = MidnightUtils.maxBuyPrice(MIN_BUY_YIELD, _timeToMaturity(), 0);

        assertEq(midnight.continuousFee(marketId), 0);

        uint256 betweenTick = _tickAtOrAbove(ceilingBound + 1);
        uint256 aboveTick   = _tickAtOrAbove(liveBound + 1);

        assertGt(aboveTick, betweenTick);
        assertLe(MidnightTickLib.tickToPrice(betweenTick), liveBound);

        _setConfig(uint16(aboveTick), TICK_98, MAX_CONTINUOUS_FEE_CBPS, 0);

        _takeExpectRevert(
            _makerOffer(true, aboveTick, seedUnits), seedUnits / 4, "MidnightFacet/fill-yield-too-low"
        );

        Offer memory buy = _makerOffer(true, betweenTick, seedUnits);

        _take(buy, seedUnits / 4);

        assertEq(_credit(), seedUnits / 4);

        _setContinuousFee(MidnightUtils.continuousFeePerSecond(MAX_CONTINUOUS_FEE_CBPS));

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/fill-yield-too-low");
    }

    function test_makerBuy_offerCapExhausted() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        _take(buy, seedUnits);

        _takeExpectRevert(buy, 1, abi.encodeWithSignature("ConsumedUnits()"));
    }

    // The stand-in strategy refuses what the audited one refuses, so no test here leans on a
    // looser callback than production would run.
    function test_mockStrategy_mirrorsTheCallerAndPartyChecks() external {
        vm.expectRevert("MockFundingStrategy/not-midnight");
        strategy.onBuy(marketId, market, 1, 1, 0, address(almProxy), "");

        vm.expectRevert("MockFundingStrategy/not-midnight");
        strategy.onSell(marketId, market, 1, 1, 0, address(almProxy), address(strategy), "");

        vm.startPrank(MIDNIGHT);

        vm.expectRevert("MockFundingStrategy/buyer-not-proxy");
        strategy.onBuy(marketId, market, 1, 1, 0, maker, "");

        vm.expectRevert("MockFundingStrategy/seller-not-proxy");
        strategy.onSell(marketId, market, 1, 1, 0, maker, address(strategy), "");

        vm.expectRevert("MockFundingStrategy/receiver-not-strategy");
        strategy.onSell(marketId, market, 1, 1, 0, address(almProxy), address(almProxy), "");

        vm.stopPrank();
    }

    function test_makerSell_reduceOnlyStopsNakedShort() external {
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        // The proxy holds no credit, so a reduce-only sell has nothing to shed.
        _takeExpectRevert(sell, seedUnits, abi.encodeWithSignature("MakerCreditOrDebtIncreased()"));

        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

}

contract MainnetController_MidnightMaker_Retroactivity_Tests is Midnight_Maker_TestBase {

    function test_tighteningEntryTickKillsRestingOffer() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        _take(buy, seedUnits / 4);

        _setConfig(MAKER_BUY_TICK - 4, TICK_98, MAX_CONTINUOUS_FEE_CBPS, 0);

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/fill-price-too-high");
    }

    function test_tighteningEntryYieldKillsRestingOffer() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        _take(buy, seedUnits / 4);

        _setYields(5_00, MAX_SELL_YIELD);

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/fill-yield-too-low");
    }

    function test_disablingMakeKillsRestingOffer() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        _take(buy, seedUnits / 4);

        _setMakeOfferSize(0);

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/make-not-enabled");
    }

    function test_freezerDisablingMakeKillsBothLegs() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        uint256 units = seedUnits / 8;

        _take(buy,  units);
        _take(sell, units);

        assertTrue(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertTrue(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        address freezer = GroveEthereum.ALM_FREEZER;

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);

        vm.prank(freezer);
        mainnetController.midnight_disableMake(marketId);

        assertEq(mainnetController.midnight_getMarketConfig(marketId).maxMakeOfferSize, 0);

        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _takeExpectRevert(buy,  units, "MidnightFacet/make-not-enabled");
        _takeExpectRevert(sell, units, "MidnightFacet/make-not-enabled");

        vm.startPrank(address(strategy));

        vm.expectRevert("MidnightFacet/make-not-enabled");
        mainnetController.midnight_fundFill(marketId, true, 1e6, 1e6, 0);

        vm.expectRevert("MidnightFacet/make-not-enabled");
        mainnetController.midnight_fundFill(marketId, false, 1e6, 1e6, 0);

        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            freezer,
            bytes32(0)
        ));
        vm.prank(freezer);
        mainnetController.midnight_setMarketConfig(
            market,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            MAX_CONTINUOUS_FEE_CBPS,
            0,
            maxMakeOfferSize
        );

        _setMakeOfferSize(maxMakeOfferSize);

        _take(buy,  units);
        _take(sell, units);
    }

    function test_tighteningExitTickKillsRestingOffer() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        _take(sell, seedUnits / 4);

        _setConfig(TICK_99, MAKER_SELL_TICK + 4, MAX_CONTINUOUS_FEE_CBPS, 0);

        _takeExpectRevert(sell, seedUnits / 4, "MidnightFacet/fill-price-too-low");
    }

    function test_tighteningExitYieldKillsRestingOffer() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        _take(sell, seedUnits / 4);

        // At 180 days a 1% exit yield floors above the offer's tick price.
        _setYields(MIN_BUY_YIELD, 1_00);

        _takeExpectRevert(sell, seedUnits / 4, "MidnightFacet/fill-yield-too-high");
    }

    function test_zeroingStrategyKeysRevokesBothLegs() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        uint256 units = seedUnits / 8;

        _take(buy,  units);
        _take(sell, units);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(strategyBuyKey,  0, 0);
        rateLimits.setRateLimitData(strategySellKey, 0, 0);
        vm.stopPrank();

        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), true));
        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, address(strategy), false));

        _takeExpectRevert(buy,  units, "RateLimits/zero-maxAmount");
        _takeExpectRevert(sell, units, "RateLimits/zero-maxAmount");

        _onboardStrategy(address(strategy));

        _take(buy,  units);
        _take(sell, units);
    }

    function test_keyedStrategyFundsNothingUntilEnabled() external {
        MockFundingStrategy other =
            new MockFundingStrategy(MIDNIGHT, address(almProxy), address(mainnetController));

        bytes32 otherBuyKey =
            mainnetController.midnight_getStrategyBuyRateLimitKey(address(other), marketId);

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(otherBuyKey, rateLimit, 0);

        assertFalse(mainnetController.midnight_isStrategyEnabled(address(other)));
        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, address(other), true));

        Offer memory buy =
            _makerOffer(market, address(other), true, MAKER_BUY_TICK, seedUnits, BUY_GROUP);

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/strategy-not-enabled");

        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setStrategy(address(other), true);

        assertTrue(mainnetController.midnight_isCallbackAllowed(marketId, address(other), true));

        ( uint256 buyerAssets, ) = _take(buy, seedUnits / 4);

        assertEq(rateLimits.getCurrentRateLimit(otherBuyKey), rateLimit - buyerAssets);
    }

    // Each maker leg is bounded by the taker meter for its own direction, and by nothing else.
    function test_exhaustingADirectionLimitStopsThatLegOnly() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        uint256 units = seedUnits / 4;

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(buyKey, 1, 0);

        _takeExpectRevert(buy, units, "RateLimits/rate-limit-exceeded");

        _take(sell, units);

        assertLt(rateLimits.getCurrentRateLimit(sellKey), rateLimit);

        // Exiting restored no entry room, so the buy leg is still stopped.
        _takeExpectRevert(buy, units, "RateLimits/rate-limit-exceeded");

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(sellKey, 1, 0);

        _takeExpectRevert(sell, units, "RateLimits/rate-limit-exceeded");
    }

    function test_offerDiesAtExpiry() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        vm.warp(buy.expiry);

        _take(buy, seedUnits / 4);

        vm.warp(buy.expiry + 1);

        // Upstream's own expiry check fires before ours.
        _takeExpectRevert(buy, seedUnits / 4, abi.encodeWithSignature("OfferExpired()"));
    }

    function test_cancellingBuyGroupLeavesSellGroupLive() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits / 4);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        vm.prank(allocator);
        mainnetController.midnight_cancelOfferGroup(BUY_GROUP);

        _takeExpectRevert(buy, 1, abi.encodeWithSignature("ConsumedUnits()"));

        uint256 units = seedUnits / 8;

        ( , uint256 sellerAssets ) = _take(sell, units);

        assertGt(sellerAssets, 0);
    }

    function test_freezerCancellingBuyGroupKillsItsOffers() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits / 4);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        uint256 units = seedUnits / 8;

        _take(buy, units);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), units);

        address freezer = GroveEthereum.ALM_FREEZER;

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);

        vm.expectEmit(address(mainnetController));
        emit IMidnightFacet.MidnightOfferGroupCancelled(BUY_GROUP);

        vm.prank(freezer);
        mainnetController.midnight_cancelOfferGroup(BUY_GROUP);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP),  type(uint128).max);
        assertEq(midnight.consumed(address(almProxy), SELL_GROUP), 0);

        _takeExpectRevert(buy, 1, abi.encodeWithSignature("ConsumedUnits()"));

        ( , uint256 sellerAssets ) = _take(sell, units);

        assertGt(sellerAssets, 0);
    }

    function test_midnightFreezerCannotTradeOrEnableMake() external {
        Offer memory offer = _makerOffer(true, MAKER_BUY_TICK, seedUnits / 4);

        address freezer = GroveEthereum.ALM_FREEZER;

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);

        _setMakeOfferSize(0);

        bytes memory notAllocator = abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            freezer,
            keccak256("ALLOCATOR_ROLE")
        );

        vm.startPrank(freezer);

        vm.expectRevert(notAllocator);
        mainnetController.midnight_buy(marketId, offer, "", 1, type(uint256).max);

        vm.expectRevert(notAllocator);
        mainnetController.midnight_sell(marketId, offer, "", 1, 0);

        vm.expectRevert(notAllocator);
        mainnetController.midnight_redeem(marketId, 1, 0);

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            freezer,
            bytes32(0)
        ));
        mainnetController.midnight_setMarketConfig(
            market,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            MAX_CONTINUOUS_FEE_CBPS,
            0,
            maxMakeOfferSize
        );

        vm.stopPrank();

        assertEq(mainnetController.midnight_getMarketConfig(marketId).maxMakeOfferSize, 0);
    }

}

contract MainnetController_MidnightMaker_FreeGroup_Tests is Midnight_Maker_TestBase {

    bytes32 internal constant GROUP_A = keccak256("ops-group-a");
    bytes32 internal constant GROUP_B = keccak256("ops-group-b");
    bytes32 internal constant GROUP_C = keccak256("ops-group-c");

    function _offerInGroup(bool buy, bytes32 group) internal returns (Offer memory) {
        return _makerOffer(
            market,
            address(strategy),
            buy,
            buy ? MAKER_BUY_TICK : MAKER_SELL_TICK,
            seedUnits / 4,
            group
        );
    }

    function test_freeGroups_offersFillInAnyGroup() external {
        _seedCredit();

        uint256 units = seedUnits / 8;

        ( uint256 buyerAssets, ) = _take(_offerInGroup(true, GROUP_A), units);

        assertEq(buyerAssets, _makerBuyerAssets(units, MAKER_BUY_TICK));

        _take(_offerInGroup(true, GROUP_B), units);

        ( , uint256 sellerAssets ) = _take(_offerInGroup(false, GROUP_C), units);

        assertEq(sellerAssets, _makerSellerAssets(units, MAKER_SELL_TICK));

        assertEq(midnight.consumed(address(almProxy), GROUP_A), units);
        assertEq(midnight.consumed(address(almProxy), GROUP_B), units);
        assertEq(midnight.consumed(address(almProxy), GROUP_C), units);
    }

    function test_freeGroups_allocatorRetiresAnArbitraryGroup() external {
        Offer memory retired = _offerInGroup(true, GROUP_A);
        Offer memory live    = _offerInGroup(true, GROUP_B);

        vm.prank(allocator);
        mainnetController.midnight_cancelOfferGroup(GROUP_A);

        assertEq(midnight.consumed(address(almProxy), GROUP_A), type(uint128).max);

        _takeExpectRevert(retired, 1, abi.encodeWithSignature("ConsumedUnits()"));

        _take(live, seedUnits / 8);

        assertEq(midnight.consumed(address(almProxy), GROUP_B), seedUnits / 8);
    }

    function test_freeGroups_freezerRetiresAnArbitraryGroup() external {
        _seedCredit();

        Offer memory retired = _offerInGroup(false, GROUP_C);
        Offer memory live    = _offerInGroup(false, GROUP_B);

        address freezer = GroveEthereum.ALM_FREEZER;

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);

        vm.prank(freezer);
        mainnetController.midnight_cancelOfferGroup(GROUP_C);

        assertEq(midnight.consumed(address(almProxy), GROUP_C), type(uint128).max);

        _takeExpectRevert(retired, 1, abi.encodeWithSignature("ConsumedUnits()"));

        _take(live, seedUnits / 8);

        assertEq(midnight.consumed(address(almProxy), GROUP_B), seedUnits / 8);
    }

}

contract MainnetController_MidnightMaker_KillSwitch_Tests is Midnight_Maker_TestBase {

    function test_deauthorizingRatifierKillsEverything() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits / 4);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        _take(buy,  seedUnits / 8);
        _take(sell, seedUnits / 8);

        assertTrue(midnight.isAuthorized(address(almProxy), SETTER_RATIFIER));

        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setRatifierAuthorization(SETTER_RATIFIER, false);

        assertFalse(midnight.isAuthorized(address(almProxy), SETTER_RATIFIER));

        bytes memory unauthorized = abi.encodeWithSignature("RatifierUnauthorized()");

        _takeExpectRevert(buy,  seedUnits / 8, unauthorized);
        _takeExpectRevert(sell, seedUnits / 8, unauthorized);
    }

    // The authorization is total, so the set of addresses holding it is the whole blast radius.
    function test_onlyTheRatifierIsAuthorized() external view {
        address[6] memory others = [
            address(strategy),
            address(mainnetController),
            address(almProxy),
            address(rateLimits),
            maker,
            Ethereum.SPARK_PROXY
        ];

        for (uint256 i; i < others.length; ++i) {
            assertFalse(midnight.isAuthorized(address(almProxy), others[i]));
        }

        assertTrue(midnight.isAuthorized(address(almProxy), SETTER_RATIFIER));
    }

    function test_unauthorizedRatifierCannotBeSubstituted() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);
        buy.ratifier = makeAddr("rogueRatifier");

        _takeExpectRevert(
            buy,
            seedUnits / 4,
            abi.encodeWithSignature("RatifierUnauthorized()")
        );
    }

    // The authorization on Midnight stays in place, but both legs move the loan token through the
    // proxy, so a freeze stops them, as well as the group cancel and the ratifier deauthorization.
    function test_proxyFreezeStopsMakerFills() external {
        _seedCredit();

        Offer memory buy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits / 4);
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        bytes32 controllerRole = almProxy.CONTROLLER();

        vm.prank(Ethereum.SPARK_PROXY);
        almProxy.revokeRole(controllerRole, address(mainnetController));

        bytes memory frozen = abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(mainnetController),
            controllerRole
        );

        uint256 creditBefore = _credit();

        _takeExpectRevert(buy,  seedUnits / 8, frozen);
        _takeExpectRevert(sell, seedUnits / 8, frozen);

        assertEq(_credit(), creditBefore);

        vm.prank(allocator);
        vm.expectRevert(frozen);
        mainnetController.midnight_cancelOfferGroup(SELL_GROUP);

        vm.prank(Ethereum.SPARK_PROXY);
        vm.expectRevert(frozen);
        mainnetController.midnight_setRatifierAuthorization(SETTER_RATIFIER, false);

        assertTrue(midnight.isAuthorized(address(almProxy), SETTER_RATIFIER));
    }

    function test_midnightFreezerDisablesMakeAfterProxyFreeze() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        address freezer = GroveEthereum.ALM_FREEZER;

        bytes32 controllerRole = almProxy.CONTROLLER();

        vm.startPrank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);
        almProxy.revokeRole(controllerRole, address(mainnetController));
        vm.stopPrank();

        assertFalse(almProxy.hasRole(controllerRole, address(mainnetController)));

        _takeExpectRevert(
            sell,
            seedUnits / 8,
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)",
                address(mainnetController),
                controllerRole
            )
        );

        vm.expectEmit(address(mainnetController));
        emit IMidnightFacet.MidnightMakeDisabled(marketId);

        vm.prank(freezer);
        mainnetController.midnight_disableMake(marketId);

        assertEq(mainnetController.midnight_getMarketConfig(marketId).maxMakeOfferSize, 0);

        _takeExpectRevert(sell, seedUnits / 8, "MidnightFacet/make-not-enabled");

        vm.prank(address(strategy));
        vm.expectRevert("MidnightFacet/make-not-enabled");
        mainnetController.midnight_fundFill(marketId, false, 1e6, 1e6, 0);
    }

    function test_midnightFreezerCannotCancelAfterProxyFreeze() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits / 4);

        address freezer = GroveEthereum.ALM_FREEZER;

        bytes32 controllerRole = almProxy.CONTROLLER();

        vm.startPrank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);
        almProxy.revokeRole(controllerRole, address(mainnetController));
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(mainnetController),
            controllerRole
        ));
        vm.prank(freezer);
        mainnetController.midnight_cancelOfferGroup(SELL_GROUP);

        assertEq(midnight.consumed(address(almProxy), SELL_GROUP), 0);

        _takeExpectRevert(
            sell,
            seedUnits / 8,
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)",
                address(mainnetController),
                controllerRole
            )
        );
    }

    function test_midnightFreezerDisablingStrategyStopsItOnEveryMarket() external {
        _seedCredit();

        Market memory other = market;
        other.maturity += 30 days;

        bytes32 otherId = midnight.touchMarket(other);

        deal(address(weth), maker, COLLATERAL_SUPPLY);

        vm.prank(maker);
        midnight.supplyCollateral(other, 0, COLLATERAL_SUPPLY, maker);

        vm.startPrank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setMarketConfig(
            other,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            MAX_CONTINUOUS_FEE_CBPS,
            0,
            maxMakeOfferSize
        );
        rateLimits.setRateLimitData(
            mainnetController.midnight_getBuyRateLimitKey(otherId), rateLimit, 0
        );
        rateLimits.setRateLimitData(
            mainnetController.midnight_getStrategyBuyRateLimitKey(address(strategy), otherId),
            rateLimit,
            0
        );
        vm.stopPrank();

        Offer memory buy      = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits);
        Offer memory sell     = _makerOffer(false, MAKER_SELL_TICK, seedUnits);
        Offer memory otherBuy = _makerOffer(
            other, address(strategy), true, MAKER_BUY_TICK, seedUnits, keccak256("other.buy")
        );

        uint256 units = seedUnits / 8;

        _take(buy,      units);
        _take(sell,     units);
        _take(otherBuy, units);

        address freezer = GroveEthereum.ALM_FREEZER;

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(keccak256("MIDNIGHT_FREEZER_ROLE"), freezer);

        vm.expectEmit(address(mainnetController));
        emit IMidnightFacet.MidnightStrategySet(address(strategy), false);

        vm.prank(freezer);
        mainnetController.midnight_disableStrategy(address(strategy));

        assertFalse(mainnetController.midnight_isStrategyEnabled(address(strategy)));

        address strategy_ = address(strategy);

        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, strategy_, true));
        assertFalse(mainnetController.midnight_isCallbackAllowed(marketId, strategy_, false));
        assertFalse(mainnetController.midnight_isCallbackAllowed(otherId,  strategy_, true));

        _takeExpectRevert(buy,      units, "MidnightFacet/strategy-not-enabled");
        _takeExpectRevert(sell,     units, "MidnightFacet/strategy-not-enabled");
        _takeExpectRevert(otherBuy, units, "MidnightFacet/strategy-not-enabled");

        vm.prank(address(strategy));
        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        mainnetController.midnight_fundFill(otherId, true, 1e6, 1e6, 0);

        assertEq(
            mainnetController.midnight_getMarketConfig(marketId).maxMakeOfferSize, maxMakeOfferSize
        );
        assertEq(
            mainnetController.midnight_getMarketConfig(otherId).maxMakeOfferSize, maxMakeOfferSize
        );

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            freezer,
            bytes32(0)
        ));
        vm.prank(freezer);
        mainnetController.midnight_setStrategy(address(strategy), true);

        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setStrategy(address(strategy), true);

        _take(buy,      units);
        _take(sell,     units);
        _take(otherBuy, units);
    }

    function test_makeDisableLeavesTheTakerPathWorking() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        _setMakeOfferSize(0);

        _takeExpectRevert(buy, seedUnits / 4, "MidnightFacet/make-not-enabled");

        uint256 creditBefore = _credit();

        _seedCredit();

        assertEq(_credit(), creditBefore + seedUnits);
    }

}

contract MainnetController_MidnightMaker_RateLimit_Tests is Midnight_Maker_TestBase {

    uint256 internal constant BUY        = 0;
    uint256 internal constant SELL       = 1;
    uint256 internal constant REDEEM     = 2;
    uint256 internal constant STRAT_BUY  = 3;
    uint256 internal constant STRAT_SELL = 4;

    function setUp() public override {
        super.setUp();

        // No slope, so every key only ever moves by what a leg spends.
        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(buyKey,          rateLimit, 0);
        rateLimits.setRateLimitData(sellKey,         rateLimit, 0);
        rateLimits.setRateLimitData(redeemKey,       rateLimit, 0);
        rateLimits.setRateLimitData(strategyBuyKey,  rateLimit, 0);
        rateLimits.setRateLimitData(strategySellKey, rateLimit, 0);
        vm.stopPrank();
    }

    function _limits() internal view returns (uint256[5] memory limits) {
        limits[BUY]        = rateLimits.getCurrentRateLimit(buyKey);
        limits[SELL]       = rateLimits.getCurrentRateLimit(sellKey);
        limits[REDEEM]     = rateLimits.getCurrentRateLimit(redeemKey);
        limits[STRAT_BUY]  = rateLimits.getCurrentRateLimit(strategyBuyKey);
        limits[STRAT_SELL] = rateLimits.getCurrentRateLimit(strategySellKey);
    }

    function _assertSpent(uint256[5] memory before, uint256[5] memory spent) internal view {
        uint256[5] memory limits = _limits();

        for (uint256 i; i < 5; ++i) {
            assertEq(limits[i], before[i] - spent[i]);
        }
    }

    // Runs every leg once. The first round drains each key below its ceiling, where a stray
    // restore would be invisible, so only the second round's deltas are asserted.
    function _everyLeg(Offer memory makerBuy, Offer memory makerSell, bool check) internal {
        uint256 units = seedUnits / 16;

        uint256[5] memory before = _limits();
        uint256[5] memory spent;

        spent[BUY] = _buy(_offer(false, TICK_98, units), units, _proxyBalance());
        if (check) _assertSpent(before, spent);

        before = _limits();
        spent  = [uint256(0), 0, 0, 0, 0];

        spent[SELL] = _sell(_offer(true, TICK_99, units), units, 1);
        if (check) _assertSpent(before, spent);

        before = _limits();
        spent  = [uint256(0), 0, 0, 0, 0];

        _repay(units);
        spent[REDEEM] = _redeem(units, 1);
        if (check) _assertSpent(before, spent);

        before = _limits();
        spent  = [uint256(0), 0, 0, 0, 0];

        ( uint256 buyerAssets, ) = _take(makerBuy, units);
        spent[BUY]       = buyerAssets;
        spent[STRAT_BUY] = buyerAssets;
        if (check) _assertSpent(before, spent);

        before = _limits();
        spent  = [uint256(0), 0, 0, 0, 0];

        ( , uint256 sellerAssets ) = _take(makerSell, units);
        spent[SELL]       = sellerAssets;
        spent[STRAT_SELL] = sellerAssets;
        if (check) _assertSpent(before, spent);
    }

    // Takes and maker fills draw on one market budget per direction; only a maker fill also
    // draws on its strategy's key, and no leg touches a key of another direction or kind.
    function test_rateLimits_eachLegSpendsOnlyItsOwnKeys() external {
        _seedCredit();

        Offer memory makerBuy  = _makerOffer(true,  MAKER_BUY_TICK,  seedUnits);
        Offer memory makerSell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        _everyLeg(makerBuy, makerSell, false);

        uint256[5] memory limits = _limits();

        for (uint256 i; i < 5; ++i) {
            assertLt(limits[i], rateLimit);
        }

        _everyLeg(makerBuy, makerSell, true);
    }

    function test_rateLimits_twoStrategiesOnOneMarketAreMeteredIndependently() external {
        MockFundingStrategy other =
            new MockFundingStrategy(MIDNIGHT, address(almProxy), address(mainnetController));

        ( bytes32 otherBuyKey, bytes32 otherSellKey ) = _onboardStrategy(address(other));

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(otherBuyKey,  rateLimit, 0);
        rateLimits.setRateLimitData(otherSellKey, rateLimit, 0);
        vm.stopPrank();

        Offer memory ours = _makerOffer(true, MAKER_BUY_TICK, seedUnits);
        Offer memory theirs =
            _makerOffer(market, address(other), true, MAKER_BUY_TICK, 2 * seedUnits, BUY_GROUP);

        ( uint256 oursAssets,   ) = _take(ours,   seedUnits / 8);
        ( uint256 theirsAssets, ) = _take(theirs, seedUnits / 4);

        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), rateLimit - oursAssets);
        assertEq(rateLimits.getCurrentRateLimit(otherBuyKey),    rateLimit - theirsAssets);
        assertEq(rateLimits.getCurrentRateLimit(buyKey), rateLimit - oursAssets - theirsAssets);

        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit);
        assertEq(rateLimits.getCurrentRateLimit(otherSellKey),    rateLimit);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), 3 * seedUnits / 8);
    }

    // The strategy key is salted with the market, so onboarding on one market funds nothing on
    // another, even one sharing the loan token and every other piece of configuration.
    function test_rateLimits_strategyKeyCannotFundAnotherMarket() external {
        Market memory other = market;
        other.maturity += 30 days;

        bytes32 otherId = midnight.touchMarket(other);

        deal(address(weth), maker, COLLATERAL_SUPPLY);

        vm.prank(maker);
        midnight.supplyCollateral(other, 0, COLLATERAL_SUPPLY, maker);

        vm.startPrank(Ethereum.SPARK_PROXY);
        mainnetController.midnight_setMarketConfig(
            other,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            MAX_CONTINUOUS_FEE_CBPS,
            0,
            maxMakeOfferSize
        );
        rateLimits.setRateLimitData(
            mainnetController.midnight_getBuyRateLimitKey(otherId), rateLimit, 0
        );
        vm.stopPrank();

        assertFalse(mainnetController.midnight_isCallbackAllowed(otherId, address(strategy), true));

        Offer memory buy = _makerOffer(
            other, address(strategy), true, MAKER_BUY_TICK, seedUnits, keccak256("other.buy")
        );

        _takeExpectRevert(buy, seedUnits / 4, "RateLimits/zero-maxAmount");

        bytes32 otherStrategyBuyKey =
            mainnetController.midnight_getStrategyBuyRateLimitKey(address(strategy), otherId);

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(otherStrategyBuyKey, rateLimit, 0);

        assertTrue(mainnetController.midnight_isCallbackAllowed(otherId, address(strategy), true));

        ( uint256 buyerAssets, ) = _take(buy, seedUnits / 4);

        assertEq(rateLimits.getCurrentRateLimit(otherStrategyBuyKey), rateLimit - buyerAssets);

        // The first market's keys paid for none of it.
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), rateLimit);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),         rateLimit);
    }

    // A fill small enough to price at zero still reaches fundFill, which refuses it, so the take
    // reverts and nothing is metered or moved.
    function test_makerBuy_dustFillRevertsZeroAssets() external {
        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, seedUnits);

        assertEq(_makerBuyerAssets(1, MAKER_BUY_TICK), 0);

        vm.expectCall(
            address(mainnetController),
            abi.encodeWithSelector(
                IMidnightController.midnight_fundFill.selector, marketId, true, 0, 1
            ),
            1
        );

        _takeExpectRevert(buy, 1, "MidnightFacet/zero-assets");
    }

    // Midnight calls back on a zero-unit take, and fundFill refuses it. A cancel sets consumed to
    // the uint128 maximum, above this offer's maxUnits, so it then refuses the take before onSell.
    function test_makerSell_zeroUnitTakeRevertsZeroAssets() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, seedUnits);

        vm.expectCall(
            address(strategy),
            abi.encodeWithSelector(IOnSellLike.onSell.selector),
            1
        );

        vm.expectCall(
            address(mainnetController),
            abi.encodeWithSelector(
                IMidnightController.midnight_fundFill.selector, marketId, false, 0, 0
            ),
            1
        );

        _takeExpectRevert(sell, 0, "MidnightFacet/zero-assets");

        vm.prank(allocator);
        mainnetController.midnight_cancelOfferGroup(SELL_GROUP);

        _takeExpectRevert(sell, 0, abi.encodeWithSignature("ConsumedUnits()"));
    }

    // Midnight rounds a maker sell's assets up, so only an offer priced at zero (tick 0) pays
    // nothing for a unit. Its units are already gone when onSell runs, so fundFill must revert.
    function test_makerSell_zeroAssetFillReverts() external {
        _seedCredit();

        Offer memory sell = _makerOffer(false, 0, seedUnits);

        assertEq(_makerSellerAssets(1, 0), 0);

        _takeExpectRevert(sell, 1, "MidnightFacet/zero-assets");
    }
}

// Takes a proxy sell offer and pays the proxy from its own buyer callback, mid-fill.
contract MidnightProxyDonatingTaker {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;
    address public immutable proxy;

    constructor(address midnight_, address proxy_) {
        midnight = midnight_;
        proxy    = proxy_;
    }

    function approve(address token) external {
        IERC20(token).approve(midnight, type(uint256).max);
    }

    function take(
        Offer memory offer,
        bytes memory ratifierData,
        uint256      units,
        uint256      donation
    )
        external
        returns (uint256 buyerAssets, uint256 sellerAssets)
    {
        return ITakeLike(midnight).take(
            offer,
            ratifierData,
            units,
            address(this),
            address(0),
            address(this),
            abi.encode(donation)
        );
    }

    function onBuy(
        bytes32,
        Market memory market,
        uint256,
        uint256,
        uint256,
        address,
        bytes  memory data
    )
        external
        returns (bytes32)
    {
        IERC20(market.loanToken).transfer(proxy, abi.decode(data, (uint256)));

        return CALLBACK_SUCCESS;
    }

}

// Reports one wei more for every exit than Midnight paid it.
contract MidnightOverReportingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable proxy;
    address public immutable controller;

    constructor(address proxy_, address controller_) {
        proxy      = proxy_;
        controller = controller_;
    }

    function onSell(
        bytes32       marketId,
        Market memory market,
        uint256       sellerAssets,
        uint256       units,
        uint256       pendingFeeDecrease,
        address,
        address,
        bytes  memory
    )
        external
        returns (bytes32)
    {
        IERC20OZ loanToken = IERC20OZ(market.loanToken);

        SafeERC20.forceApprove(loanToken, proxy, loanToken.balanceOf(address(this)));

        IMidnightController(controller).midnight_fundFill({
            marketId   : marketId,
            buy        : false,
            assets     : sellerAssets + 1,
            units      : units,
            pendingFee : pendingFeeDecrease
        });

        return CALLBACK_SUCCESS;
    }

}

contract MainnetController_MidnightMaker_Proceeds_Tests is Midnight_Maker_TestBase {

    uint256 internal units;
    uint256 internal proceeds;

    function setUp() public override {
        super.setUp();

        _seedCredit();

        units    = seedUnits / 4;
        proceeds = _makerSellerAssets(units, MAKER_SELL_TICK);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(sellKey,         rateLimit, 0);
        rateLimits.setRateLimitData(strategySellKey, rateLimit, 0);
        vm.stopPrank();
    }

    function test_makerSell_proceedsLandInTheStrategy() external {
        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, units);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        vm.expectCall(
            address(loanToken),
            abi.encodeCall(IERC20.transferFrom, (address(strategy), address(almProxy), proceeds))
        );

        ( , uint256 sellerAssets ) = _take(sell, units);

        assertEq(sellerAssets, proceeds);

        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore + proceeds);
        assertEq(loanToken.balanceOf(address(strategy)), 0);

        assertEq(loanToken.allowance(address(strategy), address(almProxy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - proceeds);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - proceeds);
    }

    function test_makerSell_proxyInflowDuringFillIsNotCounted() external {
        MidnightProxyDonatingTaker taker =
            new MidnightProxyDonatingTaker(MIDNIGHT, address(almProxy));

        uint256 donation = 1_000 * loanUnit;

        deal(address(loanToken), address(taker), proxyBalance);

        taker.approve(address(loanToken));

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, units);

        bytes memory ratifierData = _ratifierData(sell);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        ( , uint256 sellerAssets ) = taker.take(sell, ratifierData, units, donation);

        assertEq(sellerAssets, proceeds);

        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore + donation + proceeds);
        assertEq(loanToken.balanceOf(address(strategy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - proceeds);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - proceeds);
    }

    function test_makerSell_strategyDonationIsCounted() external {
        uint256 donation = 1_000 * loanUnit;

        deal(address(loanToken), address(strategy), donation);

        Offer memory sell = _makerOffer(false, MAKER_SELL_TICK, units);

        uint256 balanceBefore = loanToken.balanceOf(address(almProxy));

        vm.expectCall(
            address(loanToken),
            abi.encodeCall(
                IERC20.transferFrom, (address(strategy), address(almProxy), proceeds + donation)
            )
        );

        ( , uint256 sellerAssets ) = _take(sell, units);

        assertEq(sellerAssets, proceeds);

        assertEq(loanToken.balanceOf(address(almProxy)), balanceBefore + proceeds + donation);
        assertEq(loanToken.balanceOf(address(strategy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - proceeds - donation);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - proceeds - donation);
    }

    function test_makerSell_proceedsBelowReportedBoundary() external {
        MidnightOverReportingStrategy over =
            new MidnightOverReportingStrategy(address(almProxy), address(mainnetController));

        _onboardStrategy(address(over));

        Offer memory sell =
            _makerOffer(market, address(over), false, MAKER_SELL_TICK, units, SELL_GROUP);

        _takeExpectRevert(sell, units, "MidnightFacet/proceeds-below-reported");

        deal(address(loanToken), address(over), 1);

        _take(sell, units);
    }

    function test_makerSell_donationDoesNotRelaxTickFloor() external {
        uint256 floorPrice = MidnightTickLib.tickToPrice(TICK_98);
        uint256 tick       = _tickBelow(floorPrice);

        uint256 reported = _makerSellerAssets(units, tick);
        uint256 donation = _divUp(units * floorPrice, 1e18) - reported;

        deal(address(loanToken), address(strategy), donation);

        _takeExpectRevert(
            _makerOffer(false, tick, units), units, "MidnightFacet/fill-price-too-low"
        );

        ( , uint256 sellerAssets ) = _take(_makerOffer(false, TICK_98, units), units);

        uint256 spent = sellerAssets + donation;

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - spent);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - spent);
    }

    function test_makerSell_donationDoesNotRelaxYieldFloor() external {
        _setConfig(
            TICK_99, TICK_SPACING, MIN_BUY_YIELD, MAX_SELL_YIELD, MAX_CONTINUOUS_FEE_CBPS, 0
        );

        assertEq(_pendingFee(), 0);

        uint256 floorPrice = _sellFloor(MAX_SELL_YIELD);
        uint256 tick       = _tickBelow(floorPrice);

        assertGt(floorPrice, MidnightTickLib.tickToPrice(TICK_SPACING));

        uint256 reported = _makerSellerAssets(units, tick);
        uint256 donation = _divUp(units * floorPrice, 1e18) - reported;

        deal(address(loanToken), address(strategy), donation);

        _takeExpectRevert(
            _makerOffer(false, tick, units), units, "MidnightFacet/fill-yield-too-high"
        );

        ( , uint256 sellerAssets ) =
            _take(_makerOffer(false, _tickAtOrAbove(floorPrice), units), units);

        uint256 spent = sellerAssets + donation;

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - spent);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - spent);
    }

}
// Reports every exit's lien at a multiple of what the fill actually shed.
contract MidnightInflatingStrategy {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    uint256 public constant FACTOR = 10;

    address public immutable proxy;
    address public immutable controller;

    constructor(address proxy_, address controller_) {
        proxy      = proxy_;
        controller = controller_;
    }

    function onSell(
        bytes32       marketId,
        Market memory market,
        uint256       sellerAssets,
        uint256       units,
        uint256       pendingFeeDecrease,
        address,
        address,
        bytes  memory
    )
        external
        returns (bytes32)
    {
        IERC20OZ loanToken = IERC20OZ(market.loanToken);

        SafeERC20.forceApprove(loanToken, proxy, loanToken.balanceOf(address(this)));

        IMidnightController(controller).midnight_fundFill({
            marketId   : marketId,
            buy        : false,
            assets     : sellerAssets,
            units      : units,
            pendingFee : pendingFeeDecrease * FACTOR
        });

        return CALLBACK_SUCCESS;
    }

}

// Buys credit off one of the proxy's sell offers and, from inside that fill, sells it straight
// into one of the proxy's buy offers before the exit has been reported.
contract MidnightNestedMakerTaker {

    bytes32 public constant CALLBACK_SUCCESS = keccak256("morpho.midnight.callbackSuccess");

    address public immutable midnight;

    constructor(address midnight_) {
        midnight = midnight_;
    }

    function approve(address token) external {
        IERC20(token).approve(midnight, type(uint256).max);
    }

    function take(Offer memory offer, bytes memory ratifierData, uint256 units, bytes memory data)
        external
    {
        ITakeLike(midnight).take(
            offer, ratifierData, units, address(this), address(0), address(this), data
        );
    }

    function onBuy(bytes32, Market memory, uint256, uint256, uint256, address, bytes memory data)
        external
        returns (bytes32)
    {
        ( Offer memory offer, bytes memory ratifierData, uint256 units ) =
            abi.decode(data, (Offer, bytes, uint256));

        ITakeLike(midnight).take(
            offer, ratifierData, units, address(this), address(this), address(0), ""
        );

        return CALLBACK_SUCCESS;
    }

}

abstract contract Midnight_Maker_PendingFee_TestBase is Midnight_Maker_TestBase {

    // Tight enough that the yield-implied floor sits well above every tick floor in play.
    uint16 internal constant EXIT_YIELD = 2_00;

    // Moves the tick floor out of the way, so the fee-dependent yield floor is the one that binds.
    function _openExitTickFloor() internal {
        _setConfig(TICK_99, TICK_SPACING, MIN_BUY_YIELD, EXIT_YIELD, MAX_CONTINUOUS_FEE_CBPS, 0);
    }

    function _exitFloor(uint256 feePerUnit) internal view returns (uint256) {
        return MidnightUtils.minSellPrice(
            EXIT_YIELD, _timeToMaturity(), MidnightUtils.WAD, feePerUnit
        );
    }

}

contract MainnetController_MidnightMaker_PendingFee_Tests is Midnight_Maker_PendingFee_TestBase {

    function setUp() public override {
        super.setUp();

        _setContinuousFee(MidnightUtils.MAX_CONTINUOUS_FEE);

        _seedCredit();

        _openExitTickFloor();
    }

    // Midnight hands the shed lien to onSell, and the honest number lowers the floor below where
    // a lien-free position would sit, so this fill clears only because the fee was reported.
    function test_makerSell_pendingFee_partialExit() external {
        uint256 credit     = _credit();
        uint256 pendingFee = _pendingFee();

        assertGt(pendingFee, 0);

        uint256 heldFloor = _exitFloor(_lienPerUnit());
        uint256 zeroFloor = _exitFloor(0);

        uint256 tick = _tickAtOrAbove((heldFloor + zeroFloor) / 2);

        assertLt(MidnightTickLib.tickToPrice(tick), zeroFloor);

        uint256 units = credit / 2;
        uint256 shed  = _divUp(pendingFee * units, credit);

        Offer memory sell = _makerOffer(false, tick, units);

        vm.expectCall(
            address(strategy),
            abi.encodeCall(
                IOnSellLike.onSell,
                (
                    marketId,
                    market,
                    _makerSellerAssets(units, tick),
                    units,
                    shed,
                    address(almProxy),
                    address(strategy),
                    new bytes(0)
                )
            )
        );

        ( , uint256 sellerAssets ) = _take(sell, units);

        assertEq(_credit(),     credit - units);
        assertEq(_pendingFee(), pendingFee - shed);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         rateLimit - sellerAssets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), rateLimit - sellerAssets);
    }

    // A full exit leaves no position to read the lien back from, so it prices lien-free: the
    // price a partial exit clears at is refused, and the lien-free floor itself clears.
    function test_makerSell_pendingFee_fullExit() external {
        uint256 credit = _credit();

        uint256 zeroFloor = _exitFloor(0);

        uint256 below = _tickAtOrAbove((_exitFloor(_lienPerUnit()) + zeroFloor) / 2);

        assertLt(MidnightTickLib.tickToPrice(below), zeroFloor);

        _takeExpectRevert(
            _makerOffer(false, below, credit), credit, "MidnightFacet/fill-yield-too-high"
        );

        uint256 tick = _tickAtOrAbove(zeroFloor);

        _take(_makerOffer(false, tick, credit), credit);

        assertEq(_credit(),     0);
        assertEq(_pendingFee(), 0);

        assertEq(midnight.debt(marketId, address(almProxy)), 0);
    }

    // The reported lien is clamped to what the position still carries, so overstating it cannot
    // buy a lower floor: a price the inflated report would justify is still refused.
    function test_makerSell_inflatedPendingFeeHasNoEffect() external {
        MidnightInflatingStrategy inflating =
            new MidnightInflatingStrategy(address(almProxy), address(mainnetController));

        _onboardStrategy(address(inflating));

        uint256 lien = _lienPerUnit();

        uint256 heldFloor     = _exitFloor(lien);
        uint256 inflatedFloor = _exitFloor(lien * inflating.FACTOR());

        uint256 cheap = _tickAtOrAbove((inflatedFloor + heldFloor) / 2);

        assertLt(MidnightTickLib.tickToPrice(cheap), heldFloor);

        uint256 units = _credit() / 2;

        _takeExpectRevert(
            _makerOffer(market, address(inflating), false, cheap, units, SELL_GROUP),
            units,
            "MidnightFacet/fill-yield-too-high"
        );

        uint256 fair = _tickAtOrAbove((heldFloor + _exitFloor(0)) / 2);

        _take(_makerOffer(market, address(inflating), false, fair, units, SELL_GROUP), units);

        assertEq(_credit(), seedUnits - units);
    }

}

contract MainnetController_MidnightMaker_NestedFill_Tests is Midnight_Maker_PendingFee_TestBase {

    MidnightNestedMakerTaker internal taker;

    function setUp() public override {
        super.setUp();

        // Bought lien-free, then the market's fee rises: new credit now carries a lien the
        // position's own units do not.
        _seedCredit();

        _setContinuousFee(MidnightUtils.MAX_CONTINUOUS_FEE);

        _openExitTickFloor();

        taker = new MidnightNestedMakerTaker(MIDNIGHT);

        deal(address(loanToken), address(taker), proxyBalance);

        taker.approve(address(loanToken));
    }

    function _nestedExit(uint256 sellTick) internal returns (Offer memory sell, bytes memory data) {
        uint256 units = seedUnits / 2;

        Offer memory buy = _makerOffer(true, MAKER_BUY_TICK, units);

        sell = _makerOffer(false, sellTick, units);
        data = abi.encode(buy, _ratifierData(buy), units);
    }

    // Selling into our buy offer from inside our sell fill raises the lien per unit the
    // position carries once the exit is reported. The floor still prices the exit off the lien
    // the fill itself shed, here none, so the exit cannot buy itself a lower floor.
    function test_makerSell_nestedMakerBuyDoesNotLowerTheFloor() external {
        uint256 zeroFloor = _exitFloor(0);

        uint256 tick = _tickBelow(zeroFloor);

        // What the floor would fall to if it priced the position as it stands after the nested
        // buy: half the credit then carries the full lien for the remaining term.
        uint256 nestedLien =
            seedUnits / 2 * MidnightUtils.MAX_CONTINUOUS_FEE * _timeToMaturity() / seedUnits;

        assertGt(MidnightTickLib.tickToPrice(tick), _exitFloor(nestedLien));

        ( Offer memory sell, bytes memory data ) = _nestedExit(tick);

        bytes memory ratifierData = _ratifierData(sell);

        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        taker.take(sell, ratifierData, seedUnits / 2, data);
    }

    // Control: at the lien-free floor the same nested exit settles, so the revert above is the
    // floor and not the nesting.
    function test_makerSell_nestedMakerBuySettlesAtTheFloor() external {
        ( Offer memory sell, bytes memory data ) = _nestedExit(_tickAtOrAbove(_exitFloor(0)));

        taker.take(sell, _ratifierData(sell), seedUnits / 2, data);

        assertEq(_credit(), seedUnits);
        assertGt(_pendingFee(), 0);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP),  seedUnits / 2);
        assertEq(midnight.consumed(address(almProxy), SELL_GROUP), seedUnits / 2);
    }

}

interface IJITControllerLike {

    function psm_swapUSDSToUSDC(uint256 usdcAmount) external;

    function psm_usdsToUSDCSwapRateLimitKey() external pure returns (bytes32);

}

// Sources each entry just in time: converts the proxy's USDS through the existing allocator PSM
// path, then draws exactly the fill from the proxy. It holds ALLOCATOR_ROLE to do the first step.
contract MidnightJITFundingStrategy {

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
        bytes32         marketId,
        Market   memory market,
        uint256         buyerAssets,
        uint256         units,
        uint256         pendingFeeIncrease,
        address         buyer,
        bytes    memory
    )
        external
        returns (bytes32)
    {
        require(msg.sender == midnight, "MidnightJITFundingStrategy/not-midnight");
        require(buyer      == proxy,    "MidnightJITFundingStrategy/buyer-not-proxy");

        IJITControllerLike(controller).psm_swapUSDSToUSDC(buyerAssets);

        IMidnightController(controller).midnight_fundFill({
            marketId   : marketId,
            buy        : true,
            assets     : buyerAssets,
            units      : units,
            pendingFee : pendingFeeIncrease
        });

        IERC20(market.loanToken).approve(midnight, buyerAssets);

        return CALLBACK_SUCCESS;
    }

}

// A sourcing strategy needs only deployment and configuration: a role grant through the
// allocator admin, its rate-limit keys, and offers naming it.
contract MainnetController_MidnightMaker_JustInTime_Tests is Midnight_Maker_TestBase {

    MidnightJITFundingStrategy internal jit;

    bytes32 internal jitBuyKey;
    bytes32 internal psmKey;

    uint256 internal usdsBalance;

    function setUp() public override {
        super.setUp();

        jit = new MidnightJITFundingStrategy(
            MIDNIGHT,
            address(almProxy),
            address(mainnetController)
        );

        ( jitBuyKey, ) = _onboardStrategy(address(jit));

        psmKey = IJITControllerLike(address(mainnetController))
            .psm_usdsToUSDCSwapRateLimitKey();

        usdsBalance = 1_000_000e18;

        // Nothing to draw on but USDS, so every loan token the fill uses is sourced in the fill.
        deal(address(loanToken), address(almProxy), 0);
        deal(address(usds),      address(almProxy), usdsBalance);
    }

    function test_makerBuy_justInTimeSourcingWithoutTheRole() external {
        Offer memory buy =
            _makerOffer(market, address(jit), true, MAKER_BUY_TICK, seedUnits, BUY_GROUP);

        _takeExpectRevert(
            buy,
            seedUnits / 2,
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)",
                address(jit),
                ALLOCATOR_ROLE
            )
        );
    }

    function test_makerBuy_justInTimeSourcing() external {
        vm.prank(allocatorAdmin);
        accessControls.grantRole(ALLOCATOR_ROLE, address(jit));

        Offer memory buy =
            _makerOffer(market, address(jit), true, MAKER_BUY_TICK, seedUnits, BUY_GROUP);

        uint256 units = seedUnits / 2;

        uint256 psmLimitBefore = rateLimits.getCurrentRateLimit(psmKey);

        ( uint256 buyerAssets, ) = _take(buy, units);

        assertEq(buyerAssets, _makerBuyerAssets(units, MAKER_BUY_TICK));

        assertEq(_credit(), units);

        assertEq(loanToken.balanceOf(address(almProxy)), 0);
        assertEq(usds.balanceOf(address(almProxy)),      usdsBalance - buyerAssets * 1e12);

        assertEq(loanToken.balanceOf(address(jit)),           0);
        assertEq(loanToken.allowance(address(jit), MIDNIGHT), 0);

        assertEq(rateLimits.getCurrentRateLimit(psmKey),    psmLimitBefore - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(jitBuyKey), rateLimit - buyerAssets);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),    rateLimit - buyerAssets);

        assertEq(midnight.consumed(address(almProxy), BUY_GROUP), units);
        assertEq(midnight.debt(marketId, address(almProxy)),      0);
    }

    function test_makerBuy_justInTimeDustFillRevertsZeroAssets() external {
        vm.prank(allocatorAdmin);
        accessControls.grantRole(ALLOCATOR_ROLE, address(jit));

        Offer memory buy =
            _makerOffer(market, address(jit), true, MAKER_BUY_TICK, seedUnits, BUY_GROUP);

        assertEq(_makerBuyerAssets(1, MAKER_BUY_TICK), 0);

        vm.expectCall(
            address(mainnetController),
            abi.encodeWithSelector(
                IMidnightController.midnight_fundFill.selector, marketId, true, 0, 1
            ),
            1
        );

        _takeExpectRevert(buy, 1, "MidnightFacet/zero-assets");
    }

}
