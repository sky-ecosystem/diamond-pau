// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Vm } from "../../../lib/forge-std/src/Vm.sol";

import { ReentrancyGuard } from "../../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { IFacet }                  from "../../../src/facets/IFacet.sol";
import { IMidnightController }     from "../../../src/facets/midnight/IMidnightController.sol";
import { IMidnightFacet }          from "../../../src/facets/midnight/IMidnightFacet.sol";
import { IAccessControls }         from "../../../src/interfaces/IAccessControls.sol";
import { IController }             from "../../../src/interfaces/IController.sol";
import { IEnumerableIntegrations } from "../../../src/interfaces/IEnumerableIntegrations.sol";
import { IRateLimits }             from "../../../src/interfaces/IRateLimits.sol";

import { BeaconConfig }   from "../../../src/libraries/BeaconConfig.sol";
import { makeBytes32Key } from "../../../src/libraries/RateLimitHelpers.sol";

import { MidnightFacet } from "../../../src/facets/midnight/MidnightFacet.sol";
import { MidnightIdLib } from "../../../src/facets/midnight/MidnightIdLib.sol";
import { MAX_TICK, MidnightTickLib } from "../../../src/facets/midnight/MidnightTickLib.sol";
import { MidnightUtils } from "../../../src/facets/midnight/MidnightUtils.sol";

import {
    CollateralParams,
    Market,
    Offer
} from "../../../src/facets/midnight/MidnightInterfaces.sol";

import { MockERC20Decimals } from "../../mocks/Mocks.sol";

import { MidnightTakeBuffer } from "../../mocks/MidnightTakeBuffer.sol";

import { Integration_TestBase } from "../TestBase.t.sol";

interface IControllerLike {

    function setMarketConfig(
        Market calldata market,
        uint16          maxBuyTick,
        uint16          minSellTick,
        uint16          minBuyYield,
        uint16          maxSellYield,
        uint16          maxContinuousFee,
        uint128         maxLossFactor,
        uint256         maxMakeOfferSize
    ) external;

    function disableMake(bytes32 marketId) external;

    function disableStrategy(address strategy) external;

    function setRatifierAuthorization(address ratifier, bool authorized) external;

    function setStrategy(address strategy, bool enabled) external;

    function cancelOfferGroup(bytes32 group) external;

    function fundFill(
        bytes32 marketId,
        bool    buy,
        uint256 assets,
        uint256 units,
        uint256 pendingFee
    ) external;

    function getMarketConfig(bytes32 marketId)
        external
        view
        returns (IMidnightFacet.MarketConfig memory);

    function getBuyRateLimitKey(bytes32 marketId) external pure returns (bytes32);

    function getRedeemRateLimitKey(bytes32 marketId) external pure returns (bytes32);

    function getSellRateLimitKey(bytes32 marketId) external pure returns (bytes32);

    function getStrategyBuyRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32);

    function getStrategySellRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32);

    function isCallbackAllowed(bytes32 marketId, address callback, bool buy)
        external
        view
        returns (bool);

    function isStrategyEnabled(address strategy) external view returns (bool);

    function midnight() external view returns (address);

    function proxy() external view returns (address);

    function setTakeBuffer(address buffer) external;

    function takeBuffer() external view returns (address);

    function updateIntegrations(bytes32[] memory integrationIds) external;

}

interface IMidnightMock {

    function toMarket(bytes32 id) external view returns (Market memory);

    function lossFactor(bytes32 id) external view returns (uint128);

    function continuousFee(bytes32 id) external view returns (uint32);

    function debt(bytes32 id, address user) external view returns (uint128);

    function updatePositionView(Market memory market, bytes32 id, address user)
        external
        view
        returns (uint128 credit, uint128 pendingFee, uint128 accruedFee);

    function setConsumed(bytes32 group, uint128 amount, address onBehalf) external;

    function setIsAuthorized(address authorized, bool newIsAuthorized, address onBehalf) external;

}

interface IERC20Mock {

    function allowance(address owner, address spender) external view returns (uint256);

    function approve(address spender, uint256 amount) external returns (bool);

    function balanceOf(address account) external view returns (uint256);

    function transfer(address to, uint256 amount) external returns (bool);

    function transferFrom(address from, address to, uint256 amount) external returns (bool);

}

// Midnight operations the proxy must never be able to perform. Declared with the real argument
// types so the selectors match upstream's, struct expansion included.
interface IMidnightForbidden {

    function supplyCollateral(
        Market memory market,
        uint256       collateralIndex,
        uint256       assets,
        address       onBehalf
    ) external;

    function withdrawCollateral(
        Market memory market,
        uint256       collateralIndex,
        uint256       assets,
        address       onBehalf,
        address       receiver
    ) external;

    function repay(
        Market memory market,
        uint256       units,
        address       onBehalf,
        address       callback,
        bytes  memory data
    ) external;

    function liquidate(
        Market memory market,
        uint256       collateralIndex,
        uint256       seizedAssets,
        uint256       repaidUnits,
        address       borrower,
        bool          postMaturityMode,
        address       receiver,
        address       callback,
        bytes  memory data
    ) external returns (uint256, uint256);

    function flashLoan(
        address[] memory tokens,
        uint256[] memory assets,
        address          callback,
        bytes     memory data
    ) external;

    function multicall(bytes[] memory calls) external;

    function borrow(Market memory market, uint256 units, address onBehalf, address receiver)
        external;

}

// The one call the facet does make through the proxy, as a control for the scan below.
interface IMidnightExpected {

    function take(
        Offer  memory offer,
        bytes  memory ratifierData,
        uint256       units,
        address       taker,
        address       receiverIfTakerIsSeller,
        address       takerCallback,
        bytes  memory takerCallbackData
    ) external returns (uint256, uint256);

}

contract Controller_MidnightFacet_Tests is Integration_TestBase {

    // Ticks around par: tickToPrice(4152) is ~0.98 and tickToPrice(4384) is ~0.99.
    uint16 internal constant TICK_98 = 4152;
    uint16 internal constant TICK_99 = 4384;

    // Centi-basis points a year, grouped as percent_bp_cbp. This is Midnight's own ceiling.
    uint16 internal constant CONTINUOUS_FEE = 1_00_00;

    // Basis points a year: a 1% floor on entries and a 10% ceiling on what an exit gives up.
    uint16 internal constant MIN_BUY_YIELD  = 1_00;
    uint16 internal constant MAX_SELL_YIELD = 10_00;

    bytes32 internal constant MARKET_ID = keccak256("market");

    bytes32 internal constant BUY_GROUP  = keccak256("buy-group");
    bytes32 internal constant SELL_GROUP = keccak256("sell-group");

    uint256 internal constant MAX_OFFER_SIZE = 1_000_000e6;
    uint256 internal constant FILL_UNITS     = 1_000e6;
    uint256 internal constant PROXY_BALANCE  = 10_000_000e6;

    address internal midnight = makeAddr("midnight");
    address internal ratifier = makeAddr("ratifier");
    address internal strategy = makeAddr("strategy");

    address internal loanToken;

    IControllerLike internal controller;
    IRateLimits     internal rateLimits;

    address internal proxy;

    // Held as fields, not a struct: the legacy pipeline cannot copy its dynamic array to storage.
    address internal marketMidnight;
    uint256 internal marketMaturity;

    address internal facetAddress;

    address internal takeBuffer;

    function setUp() external {
        controller = IControllerLike(_deploy());

        rateLimits = IRateLimits(IController(payable(address(controller))).rateLimits());
        proxy      = IController(payable(address(controller))).proxy();

        loanToken = address(new MockERC20Decimals("Loan Token", "LOAN", 6));

        deal(loanToken, proxy, PROXY_BALANCE);

        marketMidnight = midnight;
        marketMaturity = block.timestamp + 180 days;

        // OZ's functionCall rejects a void call to a codeless target, so the venue needs code.
        vm.etch(midnight, hex"00");

        address facet = address(new MidnightFacet(midnight));

        facetAddress = facet;

        vm.label(facet, "MidnightFacet");

        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](18);

        wires[0] = IEnumerableIntegrations.Wire(
            IControllerLike.setMarketConfig.selector,
            IMidnightFacet.setMarketConfig.selector
        );

        wires[1] = IEnumerableIntegrations.Wire(
            IControllerLike.getMarketConfig.selector,
            IMidnightFacet.getMarketConfig.selector
        );

        wires[2] = IEnumerableIntegrations.Wire(
            IControllerLike.getBuyRateLimitKey.selector,
            IMidnightFacet.getBuyRateLimitKey.selector
        );

        wires[3] = IEnumerableIntegrations.Wire(
            IControllerLike.getRedeemRateLimitKey.selector,
            IMidnightFacet.getRedeemRateLimitKey.selector
        );

        wires[4] = IEnumerableIntegrations.Wire(
            IControllerLike.getSellRateLimitKey.selector,
            IMidnightFacet.getSellRateLimitKey.selector
        );

        wires[5] = IEnumerableIntegrations.Wire(
            IControllerLike.midnight.selector,
            IMidnightFacet.midnight.selector
        );

        wires[6] = IEnumerableIntegrations.Wire(
            IControllerLike.disableMake.selector,
            IMidnightFacet.disableMake.selector
        );

        wires[7] = IEnumerableIntegrations.Wire(
            IControllerLike.setRatifierAuthorization.selector,
            IMidnightFacet.setRatifierAuthorization.selector
        );

        wires[8] = IEnumerableIntegrations.Wire(
            IControllerLike.cancelOfferGroup.selector,
            IMidnightFacet.cancelOfferGroup.selector
        );

        wires[9] = IEnumerableIntegrations.Wire(
            IControllerLike.fundFill.selector,
            IMidnightFacet.fundFill.selector
        );

        wires[10] = IEnumerableIntegrations.Wire(
            IControllerLike.isCallbackAllowed.selector,
            IMidnightFacet.isCallbackAllowed.selector
        );

        wires[11] = IEnumerableIntegrations.Wire(
            IControllerLike.getStrategyBuyRateLimitKey.selector,
            IMidnightFacet.getStrategyBuyRateLimitKey.selector
        );

        wires[12] = IEnumerableIntegrations.Wire(
            IControllerLike.getStrategySellRateLimitKey.selector,
            IMidnightFacet.getStrategySellRateLimitKey.selector
        );

        wires[13] = IEnumerableIntegrations.Wire(
            IControllerLike.setStrategy.selector,
            IMidnightFacet.setStrategy.selector
        );

        wires[14] = IEnumerableIntegrations.Wire(
            IControllerLike.disableStrategy.selector,
            IMidnightFacet.disableStrategy.selector
        );

        wires[15] = IEnumerableIntegrations.Wire(
            IControllerLike.isStrategyEnabled.selector,
            IMidnightFacet.isStrategyEnabled.selector
        );

        wires[16] = IEnumerableIntegrations.Wire(
            IControllerLike.setTakeBuffer.selector,
            IMidnightFacet.setTakeBuffer.selector
        );

        wires[17] = IEnumerableIntegrations.Wire(
            IControllerLike.takeBuffer.selector,
            IMidnightFacet.takeBuffer.selector
        );

        IEnumerableIntegrations.Config memory config = IEnumerableIntegrations.Config(facet, wires);

        vm.prank(beaconAdmin);
        beacon.setIntegration("MIDNIGHT_FACET", config);

        bytes32[] memory integrationIds = new bytes32[](1);
        integrationIds[0] = "MIDNIGHT_FACET";

        vm.prank(admin);
        controller.updateIntegrations(integrationIds);

        takeBuffer = address(new MidnightTakeBuffer(midnight, proxy));

        vm.prank(admin);
        controller.setTakeBuffer(takeBuffer);

        _setStrategy(strategy, true);
    }

    // Restates the current maxMakeOfferSize, since the setter writes every field.
    function _setConfig(uint16 maxBuyTick, uint16 minSellTick, uint16 maxContinuousFee) internal {
        uint256 maxMakeOfferSize = controller.getMarketConfig(_marketId()).maxMakeOfferSize;

        vm.prank(admin);
        controller.setMarketConfig(
            _market(),
            maxBuyTick,
            minSellTick,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            maxContinuousFee,
            0,
            maxMakeOfferSize
        );
    }

    function _assertConfig(
        bytes32 marketId,
        uint16  maxBuyTick,
        uint16  minSellTick,
        uint16  minBuyYield,
        uint16  maxSellYield,
        uint16  maxContinuousFee,
        uint128 maxLossFactor
    )
        internal
        view
    {
        IMidnightFacet.MarketConfig memory config = controller.getMarketConfig(marketId);

        assertEq(config.maxBuyTick,       maxBuyTick);
        assertEq(config.minSellTick,      minSellTick);
        assertEq(config.minBuyYield,      minBuyYield);
        assertEq(config.maxSellYield,     maxSellYield);
        assertEq(config.maxContinuousFee, maxContinuousFee);
        assertEq(config.maxLossFactor,    maxLossFactor);
    }

    function _clearTakeBuffer() internal {
        bytes32 location =
            keccak256(abi.encode(uint256(keccak256("sky.pau.storage.MidnightFacet.v1")) - 1)) & ~bytes32(uint256(0xff));

        bytes32 buffer = bytes32(uint256(uint160(controller.takeBuffer())));

        assertNotEq(buffer, bytes32(0));

        bytes32 slot;
        uint256 matches;

        for (uint256 i; i < 8; ++i) {
            bytes32 candidate = bytes32(uint256(location) + i);

            if (vm.load(address(controller), candidate) == buffer) {
                slot = candidate;
                ++matches;
            }
        }

        assertEq(matches, 1);

        vm.store(address(controller), slot, bytes32(0));

        assertEq(controller.takeBuffer(), address(0));
    }

    /**********************************************************************************************/
    /*** Make-side Helpers                                                                      ***/
    /**********************************************************************************************/

    function _market() internal view returns (Market memory) {
        return Market({
            chainId          : block.chainid,
            midnight         : marketMidnight,
            loanToken        : loanToken,
            collateralParams : new CollateralParams[](0),
            maturity         : marketMaturity,
            rcfThreshold     : 0,
            enterGate        : address(0),
            liquidatorGate   : address(0)
        });
    }

    function _marketId() internal view returns (bytes32) {
        return MidnightIdLib.toId(_market());
    }

    function _mockMarketExists() internal {
        _mockToMarket(_market());

        _mockContinuousFee(CONTINUOUS_FEE);
        _mockDebt(0);
        _mockPosition(0, 0);
    }

    function _mockToMarket(Market memory market) internal {
        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.toMarket, (MidnightIdLib.toId(market))),
            abi.encode(market)
        );
    }

    function _mockContinuousFee(uint16 annualCbps) internal {
        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.continuousFee, (_marketId())),
            abi.encode(MidnightUtils.continuousFeePerSecond(annualCbps))
        );
    }

    function _mockDebt(uint128 value) internal {
        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.debt, (_marketId(), proxy)),
            abi.encode(value)
        );
    }

    // The fee the proxy's remaining credit carries, which is what caps a reported exit fee.
    function _mockPosition(uint128 credit, uint128 pendingFee) internal {
        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.updatePositionView, (_market(), _marketId(), proxy)),
            abi.encode(credit, pendingFee, uint128(0))
        );
    }

    function _onboardAndEnableMake(uint128 maxLossFactor) internal {
        _mockMarketExists();

        vm.prank(admin);
        controller.setMarketConfig(
            _market(),
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            CONTINUOUS_FEE,
            maxLossFactor,
            MAX_OFFER_SIZE
        );
    }

    // Both strategy keys and the market buy key; the market sell key is set per test.
    function _onboardStrategy(uint256 maxAmount) internal {
        _setStrategyBuyLimit(strategy, maxAmount);
        _setStrategySellLimit(strategy, maxAmount);
        _setBuyLimit(maxAmount);
    }

    function _setStrategy(address strategy_, bool enabled) internal {
        vm.prank(admin);
        controller.setStrategy(strategy_, enabled);
    }

    // Key resolved before the prank: an external call in the argument list would consume it.
    function _setStrategyBuyLimit(address strategy_, uint256 maxAmount) internal {
        bytes32 key = controller.getStrategyBuyRateLimitKey(strategy_, _marketId());

        vm.prank(admin);
        rateLimits.setRateLimitData(key, maxAmount, 0);
    }

    function _setStrategySellLimit(address strategy_, uint256 maxAmount) internal {
        bytes32 key = controller.getStrategySellRateLimitKey(strategy_, _marketId());

        vm.prank(admin);
        rateLimits.setRateLimitData(key, maxAmount, 0);
    }

    function _setBuyLimit(uint256 maxAmount) internal {
        bytes32 buyKey = controller.getBuyRateLimitKey(_marketId());

        vm.prank(admin);
        rateLimits.setRateLimitData(buyKey, maxAmount, 0);
    }

    function _setSellLimit(uint256 maxAmount) internal {
        bytes32 sellKey = controller.getSellRateLimitKey(_marketId());

        vm.prank(admin);
        rateLimits.setRateLimitData(sellKey, maxAmount, 0);
    }

    function _mockLossFactor(uint128 value) internal {
        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.lossFactor, (_marketId())),
            abi.encode(value)
        );
    }

    // Mirrors fundFill's bound with the live fee at the ceiling, as _mockMarketExists sets it.
    function _maxFillPrice() internal view returns (uint256) {
        return _maxFillPrice(
            TICK_99, MIN_BUY_YIELD, MidnightUtils.continuousFeePerSecond(CONTINUOUS_FEE)
        );
    }

    function _maxFillPrice(uint16 maxBuyTick, uint16 minBuyYield, uint256 continuousFee)
        internal
        view
        returns (uint256 bound)
    {
        bound = MidnightTickLib.tickToPrice(maxBuyTick);

        uint256 yieldBound = MidnightUtils.maxBuyPrice(
            minBuyYield,
            marketMaturity - block.timestamp,
            continuousFee
        );

        if (yieldBound < bound) bound = yieldBound;
    }

    function _honestAssets(uint256 units) internal view returns (uint256) {
        return units * _maxFillPrice() / MidnightUtils.WAD;
    }

    // Same shape on the exit side, and on the unencumbered basis a ratifier can commit to.
    function _minFillPrice() internal view returns (uint256) {
        return _minFillPrice(TICK_98, MAX_SELL_YIELD, 0);
    }

    function _minFillPrice(uint16 minSellTick, uint16 maxSellYield, uint256 feePerUnit)
        internal
        view
        returns (uint256 bound)
    {
        bound = MidnightTickLib.tickToPrice(minSellTick);

        uint256 yieldBound = MidnightUtils.minSellPrice(
            maxSellYield,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            feePerUnit
        );

        if (yieldBound > bound) bound = yieldBound;
    }

    // Rounded up, matching both Midnight's mulDivUp on a maker sell and fundFill's exact bound.
    function _honestSellAssets(uint256 units) internal view returns (uint256) {
        uint256 numerator = units * _minFillPrice();

        return (numerator + MidnightUtils.WAD - 1) / MidnightUtils.WAD;
    }

    function _fundStrategySell(uint256 assets) internal {
        deal(loanToken, strategy, assets);

        vm.prank(strategy);
        IERC20Mock(loanToken).approve(proxy, assets);
    }

    function _containsSelector(bytes memory code, bytes4 selector) internal pure returns (bool) {
        for (uint256 i = 0; i + 4 <= code.length; ++i) {
            if (
                code[i]     == selector[0] &&
                code[i + 1] == selector[1] &&
                code[i + 2] == selector[2] &&
                code[i + 3] == selector[3]
            ) return true;
        }
        return false;
    }

    /**********************************************************************************************/
    /*** Constructor Tests                                                                      ***/
    /**********************************************************************************************/

    function test_constructor_zeroMidnight() external {
        vm.expectRevert("MidnightFacet/zero-midnight");
        new MidnightFacet(address(0));
    }

    function test_constructor() external {
        MidnightFacet facet = new MidnightFacet(midnight);

        assertEq(facet.midnight(), midnight);
    }

    /**********************************************************************************************/
    /*** Immutables Tests                                                                       ***/
    /**********************************************************************************************/

    function test_immutables() external view {
        assertEq(controller.midnight(), midnight);
    }

    /**********************************************************************************************/
    /*** setMarketConfig Tests                                                                  ***/
    /**********************************************************************************************/

    function _setBounds(
        Market memory market,
        uint16        maxBuyTick,
        uint16        minSellTick,
        uint16        maxSellYield,
        uint16        maxContinuousFee,
        uint256       maxMakeOfferSize
    )
        internal
    {
        controller.setMarketConfig(
            market,
            maxBuyTick,
            minSellTick,
            MIN_BUY_YIELD,
            maxSellYield,
            maxContinuousFee,
            0,
            maxMakeOfferSize
        );
    }

    function _setBounds(uint16 maxBuyTick, uint16 minSellTick, uint16 maxContinuousFee) internal {
        _setBounds(_market(), maxBuyTick, minSellTick, MAX_SELL_YIELD, maxContinuousFee, MAX_OFFER_SIZE);
    }

    function _expectNoVenueRead() internal {
        vm.expectCall(midnight, abi.encodeWithSelector(IMidnightMock.toMarket.selector), 0);
    }

    function _assertMarketConfig(
        bytes32 marketId,
        uint256 maxMakeOfferSize,
        uint256 maturity,
        address loanToken_
    )
        internal
        view
    {
        IMidnightFacet.MarketConfig memory config = controller.getMarketConfig(marketId);

        assertEq(config.maxMakeOfferSize, maxMakeOfferSize);
        assertEq(config.maturity,         maturity);
        assertEq(config.loanToken,        loanToken_);
    }

    function test_setMarketConfig_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_unauthorizedAccount() external {
        _expectAdminRoleRevert(address(this));
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_freezerCannotCall() external {
        _mockToMarket(_market());

        address freezer = _grantFreezer();

        _expectAdminRoleRevert(freezer);
        vm.prank(freezer);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 0);

        _expectAdminRoleRevert(freezer);
        vm.prank(freezer);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, MAX_OFFER_SIZE);

        _assertConfig(_marketId(), 0, 0, 0, 0, 0, 0);
        _assertMarketConfig(_marketId(), 0, 0, address(0));
    }

    function testFuzz_setMarketConfig_freezerCannotCall(uint256 maxMakeOfferSize) external {
        _onboardAndEnableMake(0);

        address freezer = _grantFreezer();

        _expectAdminRoleRevert(freezer);
        vm.prank(freezer);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, maxMakeOfferSize);

        _assertMarketConfig(_marketId(), MAX_OFFER_SIZE, marketMaturity, loanToken);
    }

    function test_setMarketConfig_allocatorCannotCall() external {
        _onboardAndEnableMake(0);

        address[2] memory callers = [allocator, unauthorized];

        for (uint256 i; i < callers.length; ++i) {
            _expectAdminRoleRevert(callers[i]);
            vm.prank(callers[i]);
            _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 0);

            _expectAdminRoleRevert(callers[i]);
            vm.prank(callers[i]);
            _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 1);
        }

        _assertMarketConfig(_marketId(), MAX_OFFER_SIZE, marketMaturity, loanToken);
    }

    function test_setMarketConfig_invalidMidnight() external {
        marketMidnight = makeAddr("otherMidnight");

        _mockToMarket(_market());
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/invalid-midnight");
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_maturityOutOfBounds() external {
        marketMaturity = uint256(type(uint64).max) + 1;

        _mockToMarket(_market());
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/maturity-oob");
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_maturityOutOfBoundsBoundary() external {
        marketMaturity = type(uint64).max;

        _mockToMarket(_market());

        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);

        _assertMarketConfig(_marketId(), MAX_OFFER_SIZE, type(uint64).max, loanToken);
    }

    function test_setMarketConfig_maxBuyTickOutOfBoundsBoundary() external {
        uint16 maxTick = uint16(MAX_TICK);

        _mockToMarket(_market());

        vm.expectRevert("MidnightFacet/max-buy-tick-oob");
        vm.prank(admin);
        _setBounds(maxTick + 1, TICK_98, CONTINUOUS_FEE);

        vm.prank(admin);
        _setBounds(maxTick, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_minSellTickZero() external {
        _mockToMarket(_market());
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/min-sell-tick-oob");
        vm.prank(admin);
        _setBounds(TICK_99, 0, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_minSellTickOutOfBoundsBoundary() external {
        uint16 maxTick = uint16(MAX_TICK);

        _mockToMarket(_market());

        vm.expectRevert("MidnightFacet/min-sell-tick-oob");
        vm.prank(admin);
        _setBounds(TICK_99, maxTick + 1, CONTINUOUS_FEE);

        vm.prank(admin);
        _setBounds(TICK_99, maxTick, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_minSellTickZeroPriceBoundary() external {
        assertEq(MidnightTickLib.tickToPrice(1), 0);
        assertGt(MidnightTickLib.tickToPrice(2), 0);

        _mockToMarket(_market());

        vm.expectRevert("MidnightFacet/min-sell-tick-oob");
        vm.prank(admin);
        _setBounds(TICK_99, 1, CONTINUOUS_FEE);

        vm.prank(admin);
        _setBounds(TICK_99, 2, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_maxContinuousFeeOutOfBoundsBoundary() external {
        _mockToMarket(_market());

        vm.expectRevert("MidnightFacet/max-continuous-fee-oob");
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE + 1);

        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_maxSellYieldZero() external {
        _mockToMarket(_market());
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/max-sell-yield-not-set");
        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, 0, CONTINUOUS_FEE, MAX_OFFER_SIZE);
    }

    function test_setMarketConfig_maxMakeOfferSizeOutOfBounds() external {
        _mockToMarket(_market());

        vm.expectRevert("MidnightFacet/max-offer-size-oob");
        vm.prank(admin);
        _setBounds(
            _market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, uint256(type(uint128).max) + 1
        );

        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, type(uint128).max);

        _assertMarketConfig(_marketId(), type(uint128).max, marketMaturity, loanToken);
    }

    function test_setMarketConfig_marketNotCreated() external {
        vm.mockCallRevert(
            midnight,
            abi.encodeCall(IMidnightMock.toMarket, (_marketId())),
            abi.encodeWithSignature("MarketNotCreated()")
        );

        vm.expectRevert(abi.encodeWithSignature("MarketNotCreated()"));
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    // The id commits to the maturity, so only a venue contradicting its own storage trips this.
    function test_setMarketConfig_marketMismatch() external {
        Market memory lying = _market();

        lying.maturity = marketMaturity + 1;

        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.toMarket, (_marketId())),
            abi.encode(lying)
        );

        vm.expectRevert("MidnightFacet/market-mismatch");
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_unauthorizedBeforeInvalidMidnight() external {
        marketMidnight = makeAddr("otherMidnight");

        _expectAdminRoleRevert(address(this));
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_invalidMidnightBeforeMaturity() external {
        marketMidnight = makeAddr("otherMidnight");
        marketMaturity = uint256(type(uint64).max) + 1;

        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/invalid-midnight");
        vm.prank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_maturityBeforeBounds() external {
        marketMaturity = uint256(type(uint64).max) + 1;

        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/maturity-oob");
        vm.prank(admin);
        _setBounds(uint16(MAX_TICK) + 1, TICK_98, CONTINUOUS_FEE);
    }

    function test_setMarketConfig_boundsInOrder() external {
        uint16 oobTick = uint16(MAX_TICK) + 1;

        _expectNoVenueRead();

        vm.startPrank(admin);

        vm.expectRevert("MidnightFacet/max-buy-tick-oob");
        _setBounds(_market(), oobTick, 0, 0, CONTINUOUS_FEE + 1, MAX_OFFER_SIZE);

        vm.expectRevert("MidnightFacet/min-sell-tick-oob");
        _setBounds(_market(), TICK_99, 0, 0, CONTINUOUS_FEE + 1, MAX_OFFER_SIZE);

        vm.expectRevert("MidnightFacet/max-continuous-fee-oob");
        _setBounds(_market(), TICK_99, TICK_98, 0, CONTINUOUS_FEE + 1, MAX_OFFER_SIZE);

        vm.stopPrank();
    }

    function test_setMarketConfig_boundsBeforeMaxMakeOfferSize() external {
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/max-sell-yield-not-set");
        vm.prank(admin);
        _setBounds(
            _market(), TICK_99, TICK_98, 0, CONTINUOUS_FEE, uint256(type(uint128).max) + 1
        );
    }

    function test_setMarketConfig_maxMakeOfferSizeBeforeVenueChecks() external {
        _expectNoVenueRead();

        vm.expectRevert("MidnightFacet/max-offer-size-oob");
        vm.prank(admin);
        _setBounds(
            _market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, uint256(type(uint128).max) + 1
        );
    }

    function test_setMarketConfig_takeBufferNotSet() external {
        _mockToMarket(_market());

        _clearTakeBuffer();

        vm.expectRevert(bytes(""));
        vm.prank(admin);
        controller.setMarketConfig(
            _market(), TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, CONTINUOUS_FEE, 0, 0
        );
    }

    function test_setMarketConfig() external {
        _mockToMarket(_market());

        _assertConfig(_marketId(), 0, 0, 0, 0, 0, 0);
        _assertMarketConfig(_marketId(), 0, 0, address(0));

        vm.record();

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightMarketConfigSet(
            _marketId(),
            loanToken,
            marketMaturity,
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            CONTINUOUS_FEE,
            1,
            MAX_OFFER_SIZE
        );

        vm.prank(admin);
        controller.setMarketConfig(
            _market(),
            TICK_99,
            TICK_98,
            MIN_BUY_YIELD,
            MAX_SELL_YIELD,
            CONTINUOUS_FEE,
            1,
            MAX_OFFER_SIZE
        );

        _assertReentrancyGuardWrittenToTwice(address(controller));

        _assertConfig(
            _marketId(), TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, CONTINUOUS_FEE, 1
        );
        _assertMarketConfig(_marketId(), MAX_OFFER_SIZE, marketMaturity, loanToken);

        // A zero maxBuyTick closes entries while keeping the exits onboarded, and a zero buy yield
        // floor is the loosest entry bound that still refuses to pay above par.
        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightMarketConfigSet(
            _marketId(), loanToken, marketMaturity, 0, TICK_98, 0, MAX_SELL_YIELD, 0, 0, 0
        );

        vm.prank(admin);
        controller.setMarketConfig(_market(), 0, TICK_98, 0, MAX_SELL_YIELD, 0, 0, 0);

        _assertConfig(_marketId(), 0, TICK_98, 0, MAX_SELL_YIELD, 0, 0);
        _assertMarketConfig(_marketId(), 0, marketMaturity, loanToken);
    }

    function test_setMarketConfig_approvesLoanToken() external {
        assertEq(MidnightTakeBuffer.approve.selector, bytes4(keccak256("approve(address)")));

        _mockToMarket(_market());

        assertEq(IERC20Mock(loanToken).allowance(takeBuffer, proxy),    0);
        assertEq(IERC20Mock(loanToken).allowance(takeBuffer, midnight), 0);

        vm.expectCall(takeBuffer, abi.encodeCall(MidnightTakeBuffer.approve, (loanToken)));

        vm.prank(admin);
        controller.setMarketConfig(
            _market(), TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, CONTINUOUS_FEE, 0, 0
        );

        assertEq(IERC20Mock(loanToken).allowance(takeBuffer, proxy),    type(uint256).max);
        assertEq(IERC20Mock(loanToken).allowance(takeBuffer, midnight), type(uint256).max);
    }

    function test_setMarketConfig_perMarket() external {
        Market memory other = _market();

        other.maturity = marketMaturity + 1 days;

        bytes32 otherMarketId = MidnightIdLib.toId(other);

        _mockToMarket(_market());
        _mockToMarket(other);

        vm.startPrank(admin);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);
        _setBounds(other, TICK_98, TICK_98, MAX_SELL_YIELD, 0, 1);
        vm.stopPrank();

        // Each market keeps its own config.
        _assertConfig(
            _marketId(), TICK_99, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, CONTINUOUS_FEE, 0
        );
        _assertMarketConfig(_marketId(), MAX_OFFER_SIZE, marketMaturity, loanToken);

        _assertConfig(otherMarketId, TICK_98, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, 0, 0);
        _assertMarketConfig(otherMarketId, 1, marketMaturity + 1 days, loanToken);
    }

    function test_setMarketConfig_restatesMaxMakeOfferSize() external {
        _onboardAndEnableMake(0);

        vm.prank(admin);
        controller.setMarketConfig(
            _market(), TICK_98, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, 0, 0, 0
        );

        _assertConfig(_marketId(), TICK_98, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, 0, 0);
        _assertMarketConfig(_marketId(), 0, marketMaturity, loanToken);

        vm.prank(admin);
        controller.setMarketConfig(
            _market(), TICK_98, TICK_98, MIN_BUY_YIELD, MAX_SELL_YIELD, 0, 0, 1
        );

        _assertMarketConfig(_marketId(), 1, marketMaturity, loanToken);
    }

    function test_setMarketConfig_adminZeroEmitsOnlyTheConfigEvent() external {
        _onboardAndEnableMake(0);

        vm.recordLogs();

        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 controllerLogs;

        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(controller)) continue;

            ++controllerLogs;

            assertEq(logs[i].topics[0], IMidnightFacet.MidnightMarketConfigSet.selector);
            assertEq(logs[i].topics[1], _marketId());
        }

        assertEq(controllerLogs, 1);

        _assertMarketConfig(_marketId(), 0, marketMaturity, loanToken);
    }

    /**********************************************************************************************/
    /*** setTakeBuffer Tests                                                                    ***/
    /**********************************************************************************************/

    function test_setTakeBuffer_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setTakeBuffer(takeBuffer);
    }

    function test_setTakeBuffer_unauthorized() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            DEFAULT_ADMIN_ROLE
        ));
        controller.setTakeBuffer(takeBuffer);
    }

    function test_setTakeBuffer_zeroAddress() external {
        vm.expectRevert("MidnightFacet/zero-take-buffer");
        vm.prank(admin);
        controller.setTakeBuffer(address(0));
    }

    function test_setTakeBuffer_proxyMismatch() external {
        address buffer = address(new MidnightTakeBuffer(midnight, makeAddr("otherProxy")));

        vm.expectRevert("MidnightFacet/invalid-take-buffer-proxy");
        vm.prank(admin);
        controller.setTakeBuffer(buffer);
    }

    function test_setTakeBuffer_midnightMismatch() external {
        address buffer =
            address(new MidnightTakeBuffer(makeAddr("otherMidnight"), controller.proxy()));

        vm.expectRevert("MidnightFacet/invalid-take-buffer-midnight");
        vm.prank(admin);
        controller.setTakeBuffer(buffer);
    }

    function test_setTakeBuffer_swappedConstructorArguments() external {
        address buffer = address(new MidnightTakeBuffer(controller.proxy(), midnight));

        vm.expectRevert("MidnightFacet/invalid-take-buffer-proxy");
        vm.prank(admin);
        controller.setTakeBuffer(buffer);
    }

    function test_setTakeBuffer() external {
        assertEq(IMidnightFacet.setTakeBuffer.selector, bytes4(keccak256("setTakeBuffer(address)")));
        assertEq(IMidnightFacet.takeBuffer.selector,    bytes4(keccak256("takeBuffer()")));

        assertEq(
            IMidnightFacet.MidnightTakeBufferSet.selector,
            keccak256("MidnightTakeBufferSet(address)")
        );

        address newBuffer = address(new MidnightTakeBuffer(midnight, controller.proxy()));

        assertEq(controller.takeBuffer(), takeBuffer);

        vm.record();

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightTakeBufferSet(newBuffer);

        vm.prank(admin);
        controller.setTakeBuffer(newBuffer);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(controller.takeBuffer(), newBuffer);
    }

    /**********************************************************************************************/
    /*** Rate Limit Key Tests                                                                   ***/
    /**********************************************************************************************/

    function test_getBuyRateLimitKey() external view {
        assertEq(
            controller.getBuyRateLimitKey(MARKET_ID),
            makeBytes32Key(keccak256("LIMIT_MIDNIGHT_BUY"), MARKET_ID)
        );
    }

    function test_getRedeemRateLimitKey() external view {
        assertEq(
            controller.getRedeemRateLimitKey(MARKET_ID),
            makeBytes32Key(keccak256("LIMIT_MIDNIGHT_REDEEM"), MARKET_ID)
        );
    }

    function test_getSellRateLimitKey() external view {
        assertEq(
            controller.getSellRateLimitKey(MARKET_ID),
            makeBytes32Key(keccak256("LIMIT_MIDNIGHT_SELL"), MARKET_ID)
        );
    }

    function test_getStrategyBuyRateLimitKey() external view {
        assertEq(
            controller.getStrategyBuyRateLimitKey(strategy, MARKET_ID),
            keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_STRATEGY_BUY"), strategy, MARKET_ID))
        );
    }

    function test_getStrategySellRateLimitKey() external view {
        assertEq(
            controller.getStrategySellRateLimitKey(strategy, MARKET_ID),
            keccak256(abi.encode(keccak256("LIMIT_MIDNIGHT_STRATEGY_SELL"), strategy, MARKET_ID))
        );
    }

    /**********************************************************************************************/
    /*** Forbidden Operation Tests                                                              ***/
    /**********************************************************************************************/

    // Authorizing the ratifier hands it the proxy's whole Midnight position, since isAuthorized is
    // one flat mapping. Nothing upstream narrows it, so the block has to be that no contract of
    // ours can encode these calls at all.
    function test_facetCannotEncodeForbiddenOperations() external view {
        bytes memory code = facetAddress.code;

        // Control: the scan finds a selector the facet really does use.
        assertTrue(_containsSelector(code, IMidnightExpected.take.selector));

        assertFalse(_containsSelector(code, IMidnightForbidden.supplyCollateral.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.withdrawCollateral.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.repay.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.liquidate.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.flashLoan.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.multicall.selector));
        assertFalse(_containsSelector(code, IMidnightForbidden.borrow.selector));
    }

    // Collateral operations are unreachable by name as well as by selector: the production wiring
    // gives the controller no entry point for them, so a spell cannot route one through the diamond.
    function test_controllerExposesNoCollateralEntryPoint() external {
        vm.prank(beaconAdmin);
        BeaconConfig.setMidnightIntegration(address(beacon), facetAddress);

        bytes32[] memory integrationIds = new bytes32[](1);
        integrationIds[0] = "MIDNIGHT_FACET";

        vm.prank(admin);
        controller.updateIntegrations(integrationIds);

        IEnumerableIntegrations.Wire[] memory wires =
            IEnumerableIntegrations(address(controller)).getConfig("MIDNIGHT_FACET").wires;

        assertEq(wires.length, 22);

        bytes4[2] memory forbidden = [
            IMidnightForbidden.supplyCollateral.selector,
            IMidnightForbidden.withdrawCollateral.selector
        ];

        for (uint256 i; i < forbidden.length; ++i) {
            for (uint256 j; j < wires.length; ++j) {
                assertTrue(wires[j].callSelector     != forbidden[i]);
                assertTrue(wires[j].delegateSelector != forbidden[i]);
            }

            vm.expectRevert(
                abi.encodeWithSelector(IController.CallSelectorNotWired.selector, forbidden[i])
            );
            ( bool ok, ) = address(controller).call(abi.encodeWithSelector(forbidden[i]));
            ok;
        }
    }

    /**********************************************************************************************/
    /*** disableMake Tests                                                                      ***/
    /**********************************************************************************************/

    function _grantFreezer() internal returns (address freezer) {
        freezer = makeAddr("midnightFreezer");

        IAccessControls accessControls =
            IAccessControls(IController(payable(address(controller))).accessControls());

        bytes32 role = MidnightFacet(facetAddress).MIDNIGHT_FREEZER_ROLE();

        vm.prank(admin);
        accessControls.grantRole(role, freezer);
    }

    function _expectAdminRoleRevert(address caller) internal {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            caller,
            DEFAULT_ADMIN_ROLE
        ));
    }

    function _expectFreezerRoleRevert(address caller) internal {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            caller,
            MidnightFacet(facetAddress).MIDNIGHT_FREEZER_ROLE()
        ));
    }

    function _assertSameExceptMakeOfferSize(IMidnightFacet.MarketConfig memory before)
        internal
        view
    {
        IMidnightFacet.MarketConfig memory current = controller.getMarketConfig(_marketId());

        assertEq(current.maxBuyTick,       before.maxBuyTick);
        assertEq(current.minSellTick,      before.minSellTick);
        assertEq(current.minBuyYield,      before.minBuyYield);
        assertEq(current.maxSellYield,     before.maxSellYield);
        assertEq(current.maxContinuousFee, before.maxContinuousFee);
        assertEq(current.maxLossFactor,    before.maxLossFactor);
        assertEq(current.maturity,         before.maturity);
        assertEq(current.loanToken,        before.loanToken);
        assertEq(current.maxMakeOfferSize, 0);
    }

    function test_midnightFreezerRole() external view {
        bytes32 role = MidnightFacet(facetAddress).MIDNIGHT_FREEZER_ROLE();

        assertEq(role, keccak256("MIDNIGHT_FREEZER_ROLE"));
        assertEq(role, 0x734f97facdc17c5a0364162ede289ef3fc7501314999442287d4c3f97235a585);

        assertEq(IMidnightFacet.MIDNIGHT_FREEZER_ROLE.selector, bytes4(0xf9925515));
        assertEq(IMidnightFacet.disableMake.selector,           bytes4(0x4fe7507b));
    }

    function test_disableMake_reentrancy() external {
        address freezer = _grantFreezer();

        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(freezer);
        controller.disableMake(_marketId());
    }

    function test_disableMake_unauthorizedAccount() external {
        _onboardAndEnableMake(0);

        address[4] memory callers = [address(this), admin, allocator, unauthorized];

        for (uint256 i; i < callers.length; ++i) {
            _expectFreezerRoleRevert(callers[i]);
            vm.prank(callers[i]);
            controller.disableMake(_marketId());
        }

        assertEq(controller.getMarketConfig(_marketId()).maxMakeOfferSize, MAX_OFFER_SIZE);
    }

    function test_disableMake() external {
        _onboardAndEnableMake(1);

        address freezer = _grantFreezer();

        IMidnightFacet.MarketConfig memory before = controller.getMarketConfig(_marketId());

        assertEq(before.maxMakeOfferSize, MAX_OFFER_SIZE);

        vm.record();
        vm.recordLogs();

        vm.prank(freezer);
        controller.disableMake(_marketId());

        _assertReentrancyGuardWrittenToTwice(address(controller));

        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length,       1);
        assertEq(logs[0].emitter,   address(controller));
        assertEq(logs[0].topics[0], IMidnightFacet.MidnightMakeDisabled.selector);
        assertEq(logs[0].topics[1], _marketId());
        assertEq(logs[0].data.length, 0);

        _assertSameExceptMakeOfferSize(before);
    }

    function test_disableMake_isIdempotent() external {
        _onboardAndEnableMake(0);

        address freezer = _grantFreezer();

        IMidnightFacet.MarketConfig memory before = controller.getMarketConfig(_marketId());

        for (uint256 i; i < 2; ++i) {
            vm.expectEmit(address(controller));
            emit IMidnightFacet.MidnightMakeDisabled(_marketId());

            vm.prank(freezer);
            controller.disableMake(_marketId());

            _assertSameExceptMakeOfferSize(before);
        }
    }

    function test_disableMake_unconfiguredMarket() external {
        address freezer = _grantFreezer();

        bytes32 unknown = keccak256("unconfiguredMarket");

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightMakeDisabled(unknown);

        vm.prank(freezer);
        controller.disableMake(unknown);

        _assertConfig(unknown, 0, 0, 0, 0, 0, 0);
        _assertMarketConfig(unknown, 0, 0, address(0));
    }

    function test_disableMake_readsNothingFromTheVenue() external {
        _onboardAndEnableMake(0);

        address freezer = _grantFreezer();

        IMidnightFacet.MarketConfig memory before = controller.getMarketConfig(_marketId());

        vm.mockCallRevert(
            midnight,
            abi.encodeCall(IMidnightMock.toMarket, (_marketId())),
            abi.encodeWithSignature("MarketNotCreated()")
        );

        _expectNoVenueRead();

        vm.prank(freezer);
        controller.disableMake(_marketId());

        _assertSameExceptMakeOfferSize(before);
    }

    function test_disableMake_blocksFundFillAndFlipsTheView() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        address freezer = _grantFreezer();

        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, false));

        vm.prank(freezer);
        controller.disableMake(_marketId());

        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, false));

        vm.expectRevert("MidnightFacet/make-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        vm.expectRevert("MidnightFacet/make-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    function test_disableMake_onlyTheAdminReEnables() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        address freezer = _grantFreezer();

        vm.prank(freezer);
        controller.disableMake(_marketId());

        _expectAdminRoleRevert(freezer);
        vm.prank(freezer);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, MAX_OFFER_SIZE);

        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, true));

        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, MAX_OFFER_SIZE);

        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, false));
    }

    function test_midnightFreezer_cannotCallOtherAdminSetters() external {
        address freezer = _grantFreezer();

        vm.startPrank(freezer);

        _expectAdminRoleRevert(freezer);
        _setBounds(TICK_99, TICK_98, CONTINUOUS_FEE);

        _expectAdminRoleRevert(freezer);
        controller.setRatifierAuthorization(ratifier, false);

        _expectAdminRoleRevert(freezer);
        controller.setStrategy(strategy, true);

        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** disableStrategy Tests                                                                  ***/
    /**********************************************************************************************/

    function test_disableStrategy_reentrancy() external {
        address freezer = _grantFreezer();

        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(freezer);
        controller.disableStrategy(strategy);
    }

    function test_disableStrategy_unauthorizedAccount() external {
        address[4] memory callers = [address(this), admin, allocator, unauthorized];

        for (uint256 i; i < callers.length; ++i) {
            _expectFreezerRoleRevert(callers[i]);
            vm.prank(callers[i]);
            controller.disableStrategy(strategy);
        }

        assertEq(controller.isStrategyEnabled(strategy), true);
    }

    function test_disableStrategy() external {
        address freezer = _grantFreezer();

        assertEq(controller.isStrategyEnabled(strategy), true);

        vm.record();
        vm.recordLogs();

        vm.prank(freezer);
        controller.disableStrategy(strategy);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length,       1);
        assertEq(logs[0].emitter,   address(controller));
        assertEq(logs[0].topics[0], IMidnightFacet.MidnightStrategySet.selector);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(strategy))));
        assertEq(logs[0].data,      abi.encode(false));

        assertEq(controller.isStrategyEnabled(strategy), false);
    }

    function test_disableStrategy_onlyDisables() external {
        address freezer = _grantFreezer();
        address other   = makeAddr("otherStrategy");

        for (uint256 i; i < 2; ++i) {
            vm.expectEmit(address(controller));
            emit IMidnightFacet.MidnightStrategySet(other, false);

            vm.prank(freezer);
            controller.disableStrategy(other);

            assertEq(controller.isStrategyEnabled(other), false);
        }
    }

    function test_disableStrategy_blocksFundFillAndFlipsTheView() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        address freezer = _grantFreezer();

        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, false));

        vm.prank(freezer);
        controller.disableStrategy(strategy);

        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, false));

        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);

        assertEq(controller.getMarketConfig(_marketId()).maxMakeOfferSize, MAX_OFFER_SIZE);
    }

    function test_disableStrategy_onlyTheAdminReEnables() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        address freezer = _grantFreezer();

        vm.prank(freezer);
        controller.disableStrategy(strategy);

        _expectAdminRoleRevert(freezer);
        vm.prank(freezer);
        controller.setStrategy(strategy, true);

        assertFalse(controller.isCallbackAllowed(_marketId(), strategy, true));

        _setStrategy(strategy, true);

        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, true));
        assertTrue(controller.isCallbackAllowed(_marketId(), strategy, false));
    }
    /**********************************************************************************************/
    /*** setRatifierAuthorization Tests                                                         ***/
    /**********************************************************************************************/

    function test_setRatifierAuthorization_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setRatifierAuthorization(ratifier, true);
    }

    function test_setRatifierAuthorization_unauthorizedAccount() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            DEFAULT_ADMIN_ROLE
        ));
        controller.setRatifierAuthorization(ratifier, true);
    }

    function test_setRatifierAuthorization_zeroRatifier() external {
        vm.expectRevert("MidnightFacet/zero-ratifier");
        vm.prank(admin);
        controller.setRatifierAuthorization(address(0), true);
    }

    function test_setRatifierAuthorization() external {
        vm.record();

        vm.expectCall(
            midnight,
            abi.encodeCall(IMidnightMock.setIsAuthorized, (ratifier, true, proxy))
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightRatifierAuthorizationSet(ratifier, true);

        vm.prank(admin);
        controller.setRatifierAuthorization(ratifier, true);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        vm.expectCall(
            midnight,
            abi.encodeCall(IMidnightMock.setIsAuthorized, (ratifier, false, proxy))
        );

        vm.prank(admin);
        controller.setRatifierAuthorization(ratifier, false);
    }

    /**********************************************************************************************/
    /*** setStrategy Tests                                                                      ***/
    /**********************************************************************************************/

    function test_setStrategy_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(admin);
        controller.setStrategy(strategy, true);
    }

    function test_setStrategy_unauthorizedAccount() external {
        address freezer = _grantFreezer();
        address other   = makeAddr("otherStrategy");

        address[4] memory callers = [address(this), allocator, freezer, unauthorized];

        for (uint256 i; i < callers.length; ++i) {
            _expectAdminRoleRevert(callers[i]);
            vm.prank(callers[i]);
            controller.setStrategy(other, true);
        }

        assertEq(controller.isStrategyEnabled(other), false);
    }

    function test_setStrategy() external {
        address other = makeAddr("otherStrategy");

        assertEq(controller.isStrategyEnabled(other), false);

        vm.record();

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightStrategySet(other, true);

        vm.prank(admin);
        controller.setStrategy(other, true);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(controller.isStrategyEnabled(other), true);

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightStrategySet(other, false);

        vm.prank(admin);
        controller.setStrategy(other, false);

        assertEq(controller.isStrategyEnabled(other), false);
    }
    /**********************************************************************************************/
    /*** cancelOfferGroup Tests                                                                 ***/
    /**********************************************************************************************/

    function test_cancelOfferGroup_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.cancelOfferGroup(BUY_GROUP);
    }

    function test_cancelOfferGroup_unauthorizedAccount() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            ALLOCATOR_ROLE
        ));
        controller.cancelOfferGroup(BUY_GROUP);

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            unauthorized,
            ALLOCATOR_ROLE
        ));
        vm.prank(unauthorized);
        controller.cancelOfferGroup(BUY_GROUP);
    }

    function test_cancelOfferGroup_freezer() external {
        address freezer = _grantFreezer();

        vm.record();

        vm.expectCall(
            midnight,
            abi.encodeCall(
                IMidnightMock.setConsumed,
                (SELL_GROUP, type(uint128).max, proxy)
            )
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightOfferGroupCancelled(SELL_GROUP);

        vm.prank(freezer);
        controller.cancelOfferGroup(SELL_GROUP);

        _assertReentrancyGuardWrittenToTwice(address(controller));
    }

    function test_cancelOfferGroup_selector() external pure {
        assertEq(IMidnightFacet.cancelOfferGroup.selector, bytes4(0x287c1295));
    }

    function test_cancelOfferGroup() external {
        vm.record();

        vm.expectCall(
            midnight,
            abi.encodeCall(
                IMidnightMock.setConsumed,
                (BUY_GROUP, type(uint128).max, proxy)
            )
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightOfferGroupCancelled(BUY_GROUP);

        vm.prank(allocator);
        controller.cancelOfferGroup(BUY_GROUP);

        _assertReentrancyGuardWrittenToTwice(address(controller));
    }

    function testFuzz_cancelOfferGroup_allocatorAnyGroupId(bytes32 group) external {
        vm.expectCall(
            midnight,
            abi.encodeCall(IMidnightMock.setConsumed, (group, type(uint128).max, proxy))
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightOfferGroupCancelled(group);

        vm.prank(allocator);
        controller.cancelOfferGroup(group);
    }

    function testFuzz_cancelOfferGroup_freezerAnyGroupId(bytes32 group) external {
        address freezer = _grantFreezer();

        vm.expectCall(
            midnight,
            abi.encodeCall(IMidnightMock.setConsumed, (group, type(uint128).max, proxy))
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightOfferGroupCancelled(group);

        vm.prank(freezer);
        controller.cancelOfferGroup(group);
    }

    function test_cancelOfferGroup_manyGroupsOnAnUnconfiguredMarket() external {
        address freezer = _grantFreezer();

        bytes32[3] memory groups = [bytes32(0), keccak256("otherMarket-group"), BUY_GROUP];

        for (uint256 i; i < groups.length; ++i) {
            vm.expectCall(
                midnight,
                abi.encodeCall(IMidnightMock.setConsumed, (groups[i], type(uint128).max, proxy))
            );

            vm.prank(i == 1 ? freezer : allocator);
            controller.cancelOfferGroup(groups[i]);
        }

        assertEq(controller.getMarketConfig(MARKET_ID).maxMakeOfferSize, 0);
        assertEq(controller.getMarketConfig(MARKET_ID).minSellTick,      0);
    }

    function test_groupDesignationIsGone() external {
        vm.prank(admin);
        ( bool setOk, ) = address(controller).call(
            abi.encodeWithSelector(bytes4(0xbf77777b), MARKET_ID, BUY_GROUP, SELL_GROUP)
        );

        ( bool getOk, ) = address(controller).staticcall(
            abi.encodeWithSelector(bytes4(0xafb3ade6), MARKET_ID)
        );

        assertFalse(setOk);
        assertFalse(getOk);
    }

    /**********************************************************************************************/
    /*** fundFill Tests                                                                         ***/
    /**********************************************************************************************/

    function test_fundFill_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.fundFill(MARKET_ID, true, 1, 1, 0);
    }

    function test_fundFill_strategyNotEnabled() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        _setStrategy(strategy, false);

        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);

        _setStrategy(strategy, true);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    function test_fundFill_strategyNotEnabledBeforeMakeNotEnabled() external {
        vm.expectRevert("MidnightFacet/strategy-not-enabled");
        vm.prank(unauthorized);
        controller.fundFill(MARKET_ID, true, 0, 0, 0);

        vm.expectRevert("MidnightFacet/make-not-enabled");
        vm.prank(strategy);
        controller.fundFill(MARKET_ID, true, 0, 0, 0);
    }

    // No role gates fundFill; an enabled caller still needs its own strategy key.
    function test_fundFill_zeroStrategyBuyKey() external {
        _onboardAndEnableMake(0);
        _setBuyLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        address other = makeAddr("otherStrategy");

        _setStrategy(other, true);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _setStrategyBuyLimit(strategy, MAX_OFFER_SIZE);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(other);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_zeroStrategySellKey() external {
        _onboardAndEnableMake(0);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        _setStrategySellLimit(strategy, MAX_OFFER_SIZE);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    // Each direction is its own onboarding, so a strategy keyed for entries cannot report exits.
    function test_fundFill_strategyKeyIsDirectional() external {
        _onboardAndEnableMake(0);
        _setBuyLimit(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        _setStrategyBuyLimit(strategy, MAX_OFFER_SIZE);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);

        _setStrategyBuyLimit(strategy, 0);
        _setStrategySellLimit(strategy, MAX_OFFER_SIZE);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // Offboarding is zeroing the key, and it has to bite on fills of offers already published.
    function test_fundFill_strategyOffboarded() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        _setStrategyBuyLimit(strategy, 0);
        _setStrategySellLimit(strategy, 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), false);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // With the market key unset, only a strategy-first debit can fail on the strategy's capacity.
    function test_fundFill_debitsStrategyKeyFirst() external {
        _onboardAndEnableMake(0);
        _mockLossFactor(0);

        uint256 buyAssets  = _honestAssets(FILL_UNITS);
        uint256 sellAssets = _honestSellAssets(FILL_UNITS);

        _setStrategyBuyLimit(strategy, buyAssets - 1);
        _setStrategySellLimit(strategy, sellAssets - 1);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, buyAssets, FILL_UNITS, 0);

        _fundStrategySell(sellAssets);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, sellAssets, FILL_UNITS, 0);
    }

    function test_fundFill_zeroBuyKey() external {
        _onboardAndEnableMake(0);
        _setStrategyBuyLimit(strategy, MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),    PROXY_BALANCE);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy), 0);
    }

    function test_fundFill_sell_zeroSellKey() external {
        _onboardAndEnableMake(0);
        _setStrategySellLimit(strategy, MAX_OFFER_SIZE);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    function test_fundFill_makeNotEnabled() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);

        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 0);

        vm.expectRevert("MidnightFacet/make-not-enabled");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // Both guards sit above the direction branch, so neither leg can report nothing.
    function test_fundFill_zeroAmounts() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);

        vm.expectRevert("MidnightFacet/zero-assets");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, 0, FILL_UNITS, 0);

        vm.expectRevert("MidnightFacet/zero-assets");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, 0, FILL_UNITS, 0);

        vm.expectRevert("MidnightFacet/zero-units");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), 0, 0);

        vm.expectRevert("MidnightFacet/zero-units");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), 0, 0);
    }

    // The cap is on what one fill moves, so the units only need to price the assets in.
    function test_fundFill_offerSizeTooLargeBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 units = 2 * MAX_OFFER_SIZE;

        vm.expectRevert("MidnightFacet/offer-size-too-large");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, MAX_OFFER_SIZE + 1, units, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, MAX_OFFER_SIZE, units, 0);
    }

    function test_fundFill_sell_offerSizeTooLargeBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        vm.expectRevert("MidnightFacet/offer-size-too-large");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, MAX_OFFER_SIZE + 1, MAX_OFFER_SIZE, 0);

        _fundStrategySell(MAX_OFFER_SIZE);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, MAX_OFFER_SIZE, MAX_OFFER_SIZE, 0);
    }

    function test_fundFill_lossFactorTooHighBoundary() external {
        _onboardAndEnableMake(1);
        _onboardStrategy(MAX_OFFER_SIZE);

        uint256 assets = _honestAssets(FILL_UNITS);

        _mockLossFactor(2);

        vm.expectRevert("MidnightFacet/loss-factor-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _mockLossFactor(1);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    // A slashed market is exactly when an exit matters most, so the loss factor cannot gate it.
    function test_fundFill_sell_ignoresLossFactor() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _mockLossFactor(type(uint128).max);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    function test_fundFill_fillPriceTooHighBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 honest = _honestAssets(FILL_UNITS);

        vm.expectRevert("MidnightFacet/fill-yield-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, honest + 1, FILL_UNITS, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, honest, FILL_UNITS, 0);
    }

    function test_fundFill_buyYieldBoundUsesTheLiveFee() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);
        _mockContinuousFee(0);

        _setConfig(uint16(MAX_TICK), TICK_98, CONTINUOUS_FEE);

        uint256 timeToMaturity = marketMaturity - block.timestamp;

        uint256 ceilingBound = MidnightUtils.maxBuyPrice(
            MIN_BUY_YIELD, timeToMaturity, MidnightUtils.continuousFeePerSecond(CONTINUOUS_FEE)
        );
        uint256 liveBound = MidnightUtils.maxBuyPrice(MIN_BUY_YIELD, timeToMaturity, 0);

        assertLt(liveBound, MidnightTickLib.tickToPrice(uint16(MAX_TICK)));

        uint256 assets = FILL_UNITS * liveBound / MidnightUtils.WAD;

        assertGt(assets * MidnightUtils.WAD, FILL_UNITS * ceilingBound);

        vm.expectRevert("MidnightFacet/fill-yield-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets + 1, FILL_UNITS, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(IERC20Mock(loanToken).balanceOf(strategy), assets);

        _mockContinuousFee(CONTINUOUS_FEE);

        vm.expectRevert("MidnightFacet/fill-yield-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_fillPriceTooLowBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 honest = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(honest - 1);

        vm.expectRevert("MidnightFacet/fill-price-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest - 1, FILL_UNITS, 0);

        _fundStrategySell(honest);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest, FILL_UNITS, 0);
    }

    // With the tick floor priced near zero the exit yield is the only thing left holding.
    function test_fundFill_sell_yieldFloorBinds() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _setConfig(TICK_99, 2, CONTINUOUS_FEE);

        uint256 floorPrice = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            0
        );

        assertGt(floorPrice, MidnightTickLib.tickToPrice(2));

        uint256 honest =
            (FILL_UNITS * floorPrice + MidnightUtils.WAD - 1) / MidnightUtils.WAD;

        _fundStrategySell(honest - 1);

        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest - 1, FILL_UNITS, 0);

        _fundStrategySell(honest);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest, FILL_UNITS, 0);
    }

    function test_fundFill_continuousFeeTooHighBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.continuousFee, (_marketId())),
            abi.encode(MidnightUtils.continuousFeePerSecond(CONTINUOUS_FEE) + 1)
        );

        vm.expectRevert("MidnightFacet/continuous-fee-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _mockContinuousFee(CONTINUOUS_FEE);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    // Same order as the sibling controller, so both hosts report the same reason for one market.
    function test_fundFill_continuousFeeCheckedBeforeLossFactor() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(1);

        _mockContinuousFee(CONTINUOUS_FEE);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.expectRevert("MidnightFacet/loss-factor-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.continuousFee, (_marketId())),
            abi.encode(MidnightUtils.continuousFeePerSecond(CONTINUOUS_FEE) + 1)
        );

        vm.expectRevert("MidnightFacet/continuous-fee-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    // An exit is a report, not a transfer, so the live fee has no bearing on what it may accept.
    function test_fundFill_sell_ignoresContinuousFee() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.continuousFee, (_marketId())),
            abi.encode(type(uint32).max)
        );

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    function test_fundFill_sell_openedDebt() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _mockDebt(1);

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.expectRevert("MidnightFacet/debt-not-zero");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);

        _mockDebt(0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // A debt-free entry cannot be what the guard is reading, or it would pass on an exit too.
    function test_fundFill_ignoresDebtOnEntry() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        _mockDebt(1);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // The reported fee only ever tightens the floor, so an honest report of zero is the loosest.
    function test_fundFill_sell_reportedFeeOnlyTightens() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        // Lower the tick floor out of the way so the yield rail is what the fee moves.
        _setConfig(TICK_99, 2, CONTINUOUS_FEE);

        uint256 unencumbered = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            0
        );

        uint256 honest = (FILL_UNITS * unencumbered + MidnightUtils.WAD - 1) / MidnightUtils.WAD;

        // The position carries half a unit of fee per unit, but the fill reports only a quarter.
        _mockPosition(uint128(FILL_UNITS), uint128(FILL_UNITS / 2));

        uint256 relieved = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            MidnightUtils.WAD / 4
        );

        uint256 corroborated = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            MidnightUtils.WAD / 2
        );

        assertLt(relieved,     unencumbered);
        assertLt(corroborated, relieved);

        uint256 floorWithRelief =
            (FILL_UNITS * relieved + MidnightUtils.WAD - 1) / MidnightUtils.WAD;

        assertLt(floorWithRelief, honest);

        _fundStrategySell(floorWithRelief - 1);

        // Below the quarter the fill reported, even though the venue would corroborate a half.
        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floorWithRelief - 1, FILL_UNITS, FILL_UNITS / 4);

        _fundStrategySell(floorWithRelief);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floorWithRelief, FILL_UNITS, FILL_UNITS / 4);
    }

    // Overstating the lien is the whole attack: the venue's own ratio is what the floor uses.
    function test_fundFill_sell_overstatedFeeIsClamped() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _setConfig(TICK_99, 2, CONTINUOUS_FEE);

        // The position carries no fee at all, so no relief is corroborated.
        _mockPosition(uint128(FILL_UNITS), 0);

        uint256 unencumbered = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            0
        );

        uint256 floor = (FILL_UNITS * unencumbered + MidnightUtils.WAD - 1) / MidnightUtils.WAD;

        _fundStrategySell(floor - 1);

        // Claiming a unit of fee per unit would drive the yield rail to zero if it were trusted.
        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor - 1, FILL_UNITS, FILL_UNITS - 1);

        _fundStrategySell(floor);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor, FILL_UNITS, FILL_UNITS - 1);
    }

    // A full exit leaves no ratio behind, so it has to price as though no fee was shed.
    function test_fundFill_sell_fullExitPricesUnencumbered() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _setConfig(TICK_99, 2, CONTINUOUS_FEE);

        _mockPosition(0, 0);

        uint256 unencumbered = MidnightUtils.minSellPrice(
            MAX_SELL_YIELD,
            marketMaturity - block.timestamp,
            MidnightUtils.WAD,
            0
        );

        uint256 floor = (FILL_UNITS * unencumbered + MidnightUtils.WAD - 1) / MidnightUtils.WAD;

        _fundStrategySell(floor - 1);

        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor - 1, FILL_UNITS, FILL_UNITS / 2);

        _fundStrategySell(floor);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor, FILL_UNITS, FILL_UNITS / 2);
    }

    function testFuzz_fundFill_honestFillIsFundable(uint256 units) external {
        // One unit prices to nothing, which trips the zero-assets guard instead of the bound.
        units = bound(units, 2, MAX_OFFER_SIZE);

        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 honest = _honestAssets(units);

        // On a small fill one wei over the yield ceiling is also over the tick ceiling.
        vm.expectRevert(_fillRevert(true, honest + 1, units, MidnightTickLib.tickToPrice(TICK_99)));
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, honest + 1, units, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, honest, units, 0);
    }

    function testFuzz_fundFill_sell_honestFillIsSettleable(uint256 units) external {
        // Below three units an honest exit prices to one wei, so a wei less is nothing at all.
        units = bound(units, 3, MAX_OFFER_SIZE);

        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 honest = _honestSellAssets(units);

        _fundStrategySell(honest - 1);

        vm.expectRevert("MidnightFacet/fill-price-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest - 1, units, 0);

        _fundStrategySell(honest);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, honest, units, 0);
    }

    function testFuzz_fundFill_passesIffCombinedBound(
        uint256 assets,
        uint256 units,
        uint16  maxBuyTick,
        uint16  minBuyYield,
        uint256 liveFee,
        bool    nearEdge
    )
        external
    {
        units      = bound(units, 1, 2 * MAX_OFFER_SIZE);
        maxBuyTick = uint16(bound(maxBuyTick, 0, MAX_TICK));
        liveFee    = bound(liveFee, 0, MidnightUtils.continuousFeePerSecond(CONTINUOUS_FEE));

        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        vm.prank(admin);
        controller.setMarketConfig(
            _market(),
            maxBuyTick,
            TICK_98,
            minBuyYield,
            MAX_SELL_YIELD,
            CONTINUOUS_FEE,
            0,
            MAX_OFFER_SIZE
        );

        vm.mockCall(
            midnight,
            abi.encodeCall(IMidnightMock.continuousFee, (_marketId())),
            abi.encode(liveFee)
        );

        uint256 combined = _maxFillPrice(maxBuyTick, minBuyYield, liveFee);

        assets = _assetsAround(assets, units * combined / MidnightUtils.WAD, nearEdge);

        ( bool funded, bytes memory reason ) = _tryFundFill(true, assets, units, 0);

        assertEq(funded, assets * MidnightUtils.WAD <= units * combined);

        if (!funded) {
            assertEq(
                reason, _fillRevert(true, assets, units, MidnightTickLib.tickToPrice(maxBuyTick))
            );
        }
    }

    function testFuzz_fundFill_sell_passesIffCombinedBound(
        uint256           assets,
        uint256           units,
        uint16            minSellTick,
        uint16            maxSellYield,
        uint256[3] memory position,
        bool              nearEdge
    )
        external
    {
        units        = bound(units, 1, 2 * MAX_OFFER_SIZE);
        minSellTick  = uint16(bound(minSellTick, 2, MAX_TICK));
        maxSellYield = uint16(bound(maxSellYield, 1, type(uint16).max));

        // creditPost, carriedFee, reportedFee
        position[0] = bound(position[0], 0, type(uint128).max);
        position[1] = bound(position[1], 0, position[0]);
        position[2] = bound(position[2], 0, type(uint128).max);

        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        vm.prank(admin);
        controller.setMarketConfig(
            _market(),
            TICK_99,
            minSellTick,
            MIN_BUY_YIELD,
            maxSellYield,
            CONTINUOUS_FEE,
            0,
            MAX_OFFER_SIZE
        );

        _mockPosition(uint128(position[0]), uint128(position[1]));

        uint256 combined = _minFillPrice(
            minSellTick,
            maxSellYield,
            _exitFeePerUnit(position[0], position[1], units, position[2])
        );

        assets = _assetsAround(
            assets, (units * combined + MidnightUtils.WAD - 1) / MidnightUtils.WAD, nearEdge
        );

        ( bool funded, bytes memory reason ) = _tryFundFill(false, assets, units, position[2]);

        assertEq(funded, assets * MidnightUtils.WAD >= units * combined);

        if (!funded) {
            assertEq(
                reason, _fillRevert(false, assets, units, MidnightTickLib.tickToPrice(minSellTick))
            );
        }
    }

    // The facet's earlier exit fee per unit, which read the position itself.
    function _exitFeePerUnit(uint256 credit, uint256 carried, uint256 units, uint256 pendingFee)
        internal
        pure
        returns (uint256 feePerUnit)
    {
        feePerUnit = pendingFee * MidnightUtils.WAD / units;

        uint256 carriedPerUnit = credit == 0 ? 0 : carried * MidnightUtils.WAD / credit;

        if (carriedPerUnit < feePerUnit) feePerUnit = carriedPerUnit;
    }

    function _assetsAround(uint256 seed, uint256 edge, bool nearEdge)
        internal
        pure
        returns (uint256)
    {
        if (!nearEdge) return bound(seed, 1, MAX_OFFER_SIZE);

        uint256 hi = edge + 2 < MAX_OFFER_SIZE ? edge + 2 : MAX_OFFER_SIZE;
        uint256 lo = edge > 2 ? edge - 2 : 1;

        return bound(seed, lo < hi ? lo : hi, hi);
    }

    function _tryFundFill(bool buying, uint256 assets, uint256 units, uint256 pendingFee)
        internal
        returns (bool, bytes memory)
    {
        if (!buying) _fundStrategySell(assets);

        vm.prank(strategy);
        return address(controller).call(
            abi.encodeCall(
                IControllerLike.fundFill, (_marketId(), buying, assets, units, pendingFee)
            )
        );
    }

    // The tick check runs first, so it names the revert whenever the tick bound fails.
    function _fillRevert(bool buying, uint256 assets, uint256 units, uint256 tickBound)
        internal
        pure
        returns (bytes memory)
    {
        if (buying) {
            return _errorData(
                assets * MidnightUtils.WAD > units * tickBound
                    ? "MidnightFacet/fill-price-too-high"
                    : "MidnightFacet/fill-yield-too-low"
            );
        }

        return _errorData(
            assets * MidnightUtils.WAD < units * tickBound
                ? "MidnightFacet/fill-price-too-low"
                : "MidnightFacet/fill-yield-too-high"
        );
    }

    function _errorData(string memory message) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", message);
    }

    // The 1 wei fill the open market accepts is the control leg.
    function test_fundFill_entriesClosed() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, 1, FILL_UNITS, 0);

        _setConfig(0, TICK_98, CONTINUOUS_FEE);

        vm.expectRevert("MidnightFacet/fill-price-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, 1, FILL_UNITS, 0);
    }

    // Any non-zero bound would clear a one-wei fill this many units wide.
    function test_fundFill_entriesClosedAtAnyPrice() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, 1, 1e30, 0);

        _setConfig(0, TICK_98, CONTINUOUS_FEE);

        vm.expectRevert("MidnightFacet/fill-price-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, 1, 1e30, 0);
    }

    function test_fundFill_buyRateLimitBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        _setBuyLimit(assets - 1);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _setBuyLimit(assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_sellRateLimitBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        _setSellLimit(assets - 1);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        _setSellLimit(assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    function test_fundFill_strategyBuyRateLimitBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        _setStrategyBuyLimit(strategy, assets - 1);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _setStrategyBuyLimit(strategy, assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_strategySellRateLimitBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        _setStrategySellLimit(strategy, assets - 1);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        _setStrategySellLimit(strategy, assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    function test_fundFill() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        bytes32 buyKey         = controller.getBuyRateLimitKey(_marketId());
        bytes32 strategyBuyKey = controller.getStrategyBuyRateLimitKey(strategy, _marketId());

        assertEq(rateLimits.getCurrentRateLimit(buyKey),         MAX_OFFER_SIZE);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), MAX_OFFER_SIZE);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),               PROXY_BALANCE);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy),            0);
        assertEq(IERC20Mock(loanToken).balanceOf(address(controller)), 0);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.record();

        vm.expectCall(loanToken, abi.encodeCall(IERC20Mock.transfer, (strategy, assets)));

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightFillFunded(_marketId(), strategy, true, assets, FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(rateLimits.getCurrentRateLimit(buyKey),         MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), MAX_OFFER_SIZE - assets);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),               PROXY_BALANCE - assets);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy),            assets);
        assertEq(IERC20Mock(loanToken).balanceOf(address(controller)), 0);
    }

    function test_fundFill_unlimitedStrategyRateLimit() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        _setStrategyBuyLimit(strategy, type(uint256).max);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true), true);

        bytes32 buyKey         = controller.getBuyRateLimitKey(_marketId());
        bytes32 strategyBuyKey = controller.getStrategyBuyRateLimitKey(strategy, _marketId());

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), type(uint256).max);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),         MAX_OFFER_SIZE - assets);

        assertEq(IERC20Mock(loanToken).balanceOf(strategy), assets);
    }

    function test_fundFill_sell_unlimitedStrategyRateLimit() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        _setStrategySellLimit(strategy, type(uint256).max);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);

        bytes32 sellKey         = controller.getSellRateLimitKey(_marketId());
        bytes32 strategySellKey = controller.getStrategySellRateLimitKey(strategy, _marketId());

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), type(uint256).max);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - assets);
    }

    function test_fundFill_transferFailed() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        bytes memory transferCall = abi.encodeCall(IERC20Mock.transfer, (strategy, assets));

        vm.mockCall(loanToken, transferCall, abi.encode(false));

        vm.expectRevert("MidnightFacet/transfer-failed");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        vm.mockCall(loanToken, transferCall, abi.encode(true, true));

        vm.expectRevert("MidnightFacet/transfer-failed");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    // Tokens that return nothing from transfer are still accepted.
    function test_fundFill_transferReturnsNothing() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.mockCall(loanToken, abi.encodeCall(IERC20Mock.transfer, (strategy, assets)), "");

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);
    }

    // The proxy's balance is the only source, so an under-funded proxy reverts the fill outright.
    function test_fundFill_insufficientBalance() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        deal(loanToken, proxy, assets - 1);

        vm.expectRevert();
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        deal(loanToken, proxy, assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),    0);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy), assets);
    }

    function test_fundFill_sell() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        bytes32 buyKey          = controller.getBuyRateLimitKey(_marketId());
        bytes32 sellKey         = controller.getSellRateLimitKey(_marketId());
        bytes32 strategySellKey = controller.getStrategySellRateLimitKey(strategy, _marketId());

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        vm.record();

        vm.expectCall(
            loanToken, abi.encodeCall(IERC20Mock.transferFrom, (strategy, proxy, assets))
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightFillFunded(_marketId(), strategy, false, assets, FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),          MAX_OFFER_SIZE);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),               PROXY_BALANCE + assets);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy),            0);
        assertEq(IERC20Mock(loanToken).balanceOf(address(controller)), 0);
        assertEq(IERC20Mock(loanToken).allowance(strategy, proxy),     0);
    }

    function test_fundFill_sell_proceedsBelowReportedBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets - 1);

        vm.expectRevert("MidnightFacet/proceeds-below-reported");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        _fundStrategySell(assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_strategyDonationIsCounted() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        bytes32 sellKey         = controller.getSellRateLimitKey(_marketId());
        bytes32 strategySellKey = controller.getStrategySellRateLimitKey(strategy, _marketId());

        uint256 assets   = _honestSellAssets(FILL_UNITS);
        uint256 measured = assets + FILL_UNITS / 10;

        _fundStrategySell(measured);

        vm.expectCall(
            loanToken, abi.encodeCall(IERC20Mock.transferFrom, (strategy, proxy, measured))
        );

        vm.expectEmit(address(controller));
        emit IMidnightFacet.MidnightFillFunded(_marketId(), strategy, false, measured, FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - measured);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE - measured);

        assertEq(IERC20Mock(loanToken).balanceOf(proxy),    PROXY_BALANCE + measured);
        assertEq(IERC20Mock(loanToken).balanceOf(strategy), 0);
    }

    function test_makerSell_floorUsesReportedAssetsBoundary() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        bytes32 sellKey         = controller.getSellRateLimitKey(_marketId());
        bytes32 strategySellKey = controller.getStrategySellRateLimitKey(strategy, _marketId());

        uint256 floor = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(floor + 1);

        vm.expectRevert("MidnightFacet/fill-price-too-low");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor - 1, FILL_UNITS, 0);

        vm.expectCall(
            loanToken, abi.encodeCall(IERC20Mock.transferFrom, (strategy, proxy, floor + 1))
        );

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, floor, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - floor - 1);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE - floor - 1);
    }

    function test_fundFill_sell_transferFromFailed() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        bytes memory transferFromCall =
            abi.encodeCall(IERC20Mock.transferFrom, (strategy, proxy, assets));

        vm.mockCall(loanToken, transferFromCall, abi.encode(false));

        vm.expectRevert("MidnightFacet/transferFrom-failed");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        vm.mockCall(loanToken, transferFromCall, abi.encode(true, true));

        vm.expectRevert("MidnightFacet/transferFrom-failed");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    function test_fundFill_sell_transferFromReturnsNothing() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        uint256 assets = _honestSellAssets(FILL_UNITS);

        _fundStrategySell(assets);

        vm.mockCall(
            loanToken, abi.encodeCall(IERC20Mock.transferFrom, (strategy, proxy, assets)), ""
        );

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);
    }

    // Entry, exit, entry: each leg debits its own meter and neither one restores the other's.
    function test_fundFill_roundTripRestoresNothing() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        bytes32 buyKey          = controller.getBuyRateLimitKey(_marketId());
        bytes32 sellKey         = controller.getSellRateLimitKey(_marketId());
        bytes32 strategyBuyKey  = controller.getStrategyBuyRateLimitKey(strategy, _marketId());
        bytes32 strategySellKey = controller.getStrategySellRateLimitKey(strategy, _marketId());

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),          MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey),  MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE);

        _fundStrategySell(assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),          MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey),  MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE - assets);

        // Every meter is below its ceiling now, so a restore from the entry would show.
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(buyKey),          MAX_OFFER_SIZE - 2 * assets);
        assertEq(rateLimits.getCurrentRateLimit(sellKey),         MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey),  MAX_OFFER_SIZE - 2 * assets);
        assertEq(rateLimits.getCurrentRateLimit(strategySellKey), MAX_OFFER_SIZE - assets);
    }

    // One market, two strategies: each spends its own key and both spend the shared market key.
    function test_fundFill_twoStrategiesMeteredIndependently() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        address other = makeAddr("otherStrategy");

        _setStrategy(other, true);
        _setStrategyBuyLimit(other, MAX_OFFER_SIZE);

        bytes32 buyKey      = controller.getBuyRateLimitKey(_marketId());
        bytes32 strategyKey = controller.getStrategyBuyRateLimitKey(strategy, _marketId());
        bytes32 otherKey    = controller.getStrategyBuyRateLimitKey(other,    _marketId());

        uint256 assets = _honestAssets(FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        vm.prank(other);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        vm.prank(other);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        assertEq(rateLimits.getCurrentRateLimit(strategyKey), MAX_OFFER_SIZE - assets);
        assertEq(rateLimits.getCurrentRateLimit(otherKey),    MAX_OFFER_SIZE - 2 * assets);
        assertEq(rateLimits.getCurrentRateLimit(buyKey),      MAX_OFFER_SIZE - 3 * assets);

        assertEq(IERC20Mock(loanToken).balanceOf(strategy), assets);
        assertEq(IERC20Mock(loanToken).balanceOf(other),    2 * assets);
    }

    // The exit leg never touches a buy meter, so unset buy keys cannot block it.
    function test_fundFill_sell_noBuyLimit() external {
        _onboardAndEnableMake(0);
        _setSellLimit(MAX_OFFER_SIZE);
        _setStrategySellLimit(strategy, MAX_OFFER_SIZE);

        bytes32 buyKey         = controller.getBuyRateLimitKey(_marketId());
        bytes32 strategyBuyKey = controller.getStrategyBuyRateLimitKey(strategy, _marketId());

        _fundStrategySell(_honestSellAssets(FILL_UNITS));

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, _honestSellAssets(FILL_UNITS), FILL_UNITS, 0);

        assertEq(rateLimits.getRateLimitData(buyKey).maxAmount,         0);
        assertEq(rateLimits.getRateLimitData(strategyBuyKey).maxAmount, 0);
    }

    // The strategy key is per market, so being onboarded elsewhere is no authorization here.
    function test_fundFill_strategyKeyedOnAnotherMarket() external {
        _onboardAndEnableMake(0);
        _setBuyLimit(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        bytes32 otherKey = controller.getStrategyBuyRateLimitKey(strategy, keccak256("other"));

        vm.prank(admin);
        rateLimits.setRateLimitData(otherKey, MAX_OFFER_SIZE, 0);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, _honestAssets(FILL_UNITS), FILL_UNITS, 0);
    }

    // Past maturity the yield-implied ceiling collapses onto par, leaving the tick ceiling alone.
    function test_fundFill_postMaturity() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _mockLossFactor(0);

        vm.warp(marketMaturity + 1 days);

        uint256 ceiling = FILL_UNITS * MidnightTickLib.tickToPrice(TICK_99) / MidnightUtils.WAD;

        vm.expectRevert("MidnightFacet/fill-price-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), true, ceiling + 1, FILL_UNITS, 0);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, ceiling, FILL_UNITS, 0);
    }

    // Past maturity the exit floor collapses onto par, which is above every tick floor.
    function test_fundFill_sell_postMaturity() external {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);

        vm.warp(marketMaturity + 1 days);

        _fundStrategySell(FILL_UNITS - 1);

        vm.expectRevert("MidnightFacet/fill-yield-too-high");
        vm.prank(strategy);
        controller.fundFill(_marketId(), false, FILL_UNITS - 1, FILL_UNITS, 0);

        _fundStrategySell(FILL_UNITS);

        vm.prank(strategy);
        controller.fundFill(_marketId(), false, FILL_UNITS, FILL_UNITS, 0);
    }

    /**********************************************************************************************/
    /*** isCallbackAllowed Tests                                                                ***/
    /**********************************************************************************************/

    function _onboardForView() internal {
        _onboardAndEnableMake(0);
        _onboardStrategy(MAX_OFFER_SIZE);
        _setSellLimit(MAX_OFFER_SIZE);
    }

    function test_isCallbackAllowed() external {
        _onboardForView();

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  true);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);
    }

    // Reads the ceiling, not the capacity left, so a drained key keeps its offers ratifiable.
    function test_isCallbackAllowed_drainedKeyStillAllowed() external {
        _onboardForView();
        _mockLossFactor(0);

        uint256 assets = _honestAssets(FILL_UNITS);

        _setStrategyBuyLimit(strategy, assets);

        vm.prank(strategy);
        controller.fundFill(_marketId(), true, assets, FILL_UNITS, 0);

        bytes32 strategyBuyKey = controller.getStrategyBuyRateLimitKey(strategy, _marketId());

        assertEq(rateLimits.getCurrentRateLimit(strategyBuyKey), 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true), true);
    }

    // A zero callback never reaches fundFill, so no key configuration can make it allowed.
    function test_isCallbackAllowed_zeroCallback() external {
        _onboardForView();
        _setStrategy(address(0), true);
        _setStrategyBuyLimit(address(0), MAX_OFFER_SIZE);
        _setStrategySellLimit(address(0), MAX_OFFER_SIZE);

        assertEq(controller.isCallbackAllowed(_marketId(), address(0), true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), address(0), false), false);
    }

    function test_isCallbackAllowed_makeNotEnabled() external {
        _onboardForView();

        vm.prank(admin);
        _setBounds(_market(), TICK_99, TICK_98, MAX_SELL_YIELD, CONTINUOUS_FEE, 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), false);
    }

    function test_isCallbackAllowed_zeroStrategyKey() external {
        _onboardForView();

        _setStrategyBuyLimit(strategy, 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);

        _setStrategyBuyLimit(strategy, MAX_OFFER_SIZE);
        _setStrategySellLimit(strategy, 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  true);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), false);
    }

    function test_isCallbackAllowed_zeroMarketKey() external {
        _onboardForView();

        _setBuyLimit(0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);

        _setBuyLimit(MAX_OFFER_SIZE);
        _setSellLimit(0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  true);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), false);
    }

    function test_isCallbackAllowed_otherStrategy() external {
        _onboardForView();

        address other = makeAddr("otherStrategy");

        assertEq(controller.isCallbackAllowed(_marketId(), other, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), other, false), false);
    }

    function test_isCallbackAllowed_strategyNotEnabled() external {
        _onboardForView();

        _setStrategy(strategy, false);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  false);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), false);

        _setStrategy(strategy, true);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true),  true);
        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);
    }

    function test_isCallbackAllowed_buyRequiresMaxBuyTick() external {
        _onboardForView();

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true), true);

        _closeBuyEntry();

        assertEq(controller.getMarketConfig(_marketId()).maxBuyTick,       0);
        assertEq(controller.getMarketConfig(_marketId()).maxMakeOfferSize, MAX_OFFER_SIZE);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, true), false);
    }

    function test_isCallbackAllowed_sellIgnoresMaxBuyTick() external {
        _onboardForView();

        _closeBuyEntry();

        assertEq(controller.getMarketConfig(_marketId()).maxBuyTick, 0);

        assertEq(controller.isCallbackAllowed(_marketId(), strategy, false), true);
    }

    function _closeBuyEntry() internal {
        _setConfig(0, TICK_98, CONTINUOUS_FEE);
    }

    // Excluded checks, held passing by honest assets under every cap, the live fee at the ceiling,
    // no loss factor, no debt and a funded proxy and strategy: zero-assets, zero-units,
    // offer-size-too-large, rate-limit-exceeded, continuous fee, loss factor, price other than a
    // zero maxBuyTick, debt, proceeds, transfer. The zero callback is also excluded: the view
    // hard-codes false for it.
    function testFuzz_isCallbackAllowed_matchesFundFillGates(
        bool    buying,
        bool    strategyEnabled,
        bool    makeEnabled,
        bool    strategyKeySet,
        bool    marketKeySet,
        bool    otherDirectionKeysSet,
        bool    zeroMaxBuyTick,
        uint256 maxMakeOfferSize,
        uint256 keyAmount
    )
        external
    {
        _onboardAndEnableMake(0);
        _mockLossFactor(0);

        uint256 assets = buying ? _honestAssets(FILL_UNITS) : _honestSellAssets(FILL_UNITS);

        maxMakeOfferSize = bound(maxMakeOfferSize, assets, type(uint128).max);
        keyAmount        = bound(keyAmount,        assets, type(uint256).max);

        vm.prank(admin);
        _setBounds(
            _market(),
            TICK_99,
            TICK_98,
            MAX_SELL_YIELD,
            CONTINUOUS_FEE,
            makeEnabled ? maxMakeOfferSize : 0
        );

        if (zeroMaxBuyTick) _closeBuyEntry();

        _setStrategy(strategy, strategyEnabled);

        _setViewKeys(
            buying,
            strategyKeySet        ? keyAmount : 0,
            marketKeySet          ? keyAmount : 0,
            otherDirectionKeysSet ? keyAmount : 0
        );

        bool allowed = controller.isCallbackAllowed(_marketId(), strategy, buying);

        if (!buying) _fundStrategySell(assets);

        vm.prank(strategy);
        ( bool funded, ) = address(controller).call(
            abi.encodeCall(IControllerLike.fundFill, (_marketId(), buying, assets, FILL_UNITS, 0))
        );

        assertEq(allowed, funded);
        assertEq(
            allowed,
            strategyEnabled &&
            makeEnabled &&
            strategyKeySet &&
            marketKeySet &&
            !(buying && zeroMaxBuyTick)
        );
    }

    function _setViewKeys(
        bool    buying,
        uint256 strategyAmount,
        uint256 marketAmount,
        uint256 otherAmount
    )
        internal
    {
        if (buying) {
            _setStrategyBuyLimit(strategy, strategyAmount);
            _setBuyLimit(marketAmount);
            _setStrategySellLimit(strategy, otherAmount);
            _setSellLimit(otherAmount);
        } else {
            _setStrategySellLimit(strategy, strategyAmount);
            _setSellLimit(marketAmount);
            _setStrategyBuyLimit(strategy, otherAmount);
            _setBuyLimit(otherAmount);
        }
    }

}

contract MidnightWiring_IntegrationTests is Integration_TestBase {

    bytes32 internal constant INTEGRATION = "MIDNIGHT_FACET";

    // Bumping this is the step that forces a new controller alias to be paired below.
    uint256 internal constant WIRE_COUNT = 22;

    address internal midnight = makeAddr("midnight");

    address internal controller;
    address internal facet;

    function setUp() external {
        controller = _deploy();
        facet      = address(new MidnightFacet(midnight));

        vm.prank(beaconAdmin);
        BeaconConfig.setMidnightIntegration(address(beacon), facet);

        bytes32[] memory integrationIds = new bytes32[](1);
        integrationIds[0] = INTEGRATION;

        vm.prank(admin);
        IController(payable(controller)).updateIntegrations(integrationIds);
    }

    function _expectedWires()
        internal
        pure
        returns (bytes4[] memory calls, bytes4[] memory delegates)
    {
        calls     = new bytes4[](WIRE_COUNT);
        delegates = new bytes4[](WIRE_COUNT);

        calls[0]     = IMidnightController.midnight_setMarketConfig.selector;
        delegates[0] = IMidnightFacet.setMarketConfig.selector;

        calls[1]     = IMidnightController.midnight_getMarketConfig.selector;
        delegates[1] = IMidnightFacet.getMarketConfig.selector;

        calls[2]     = IMidnightController.midnight_buy.selector;
        delegates[2] = IMidnightFacet.buy.selector;

        calls[3]     = IMidnightController.midnight_sell.selector;
        delegates[3] = IMidnightFacet.sell.selector;

        calls[4]     = IMidnightController.midnight_redeem.selector;
        delegates[4] = IMidnightFacet.redeem.selector;

        calls[5]     = IMidnightController.midnight_getBuyRateLimitKey.selector;
        delegates[5] = IMidnightFacet.getBuyRateLimitKey.selector;

        calls[6]     = IMidnightController.midnight_getSellRateLimitKey.selector;
        delegates[6] = IMidnightFacet.getSellRateLimitKey.selector;

        calls[7]     = IMidnightController.midnight_getRedeemRateLimitKey.selector;
        delegates[7] = IMidnightFacet.getRedeemRateLimitKey.selector;

        calls[8]     = IMidnightController.midnight_midnight.selector;
        delegates[8] = IMidnightFacet.midnight.selector;

        calls[9]     = IMidnightController.midnight_VERSION.selector;
        delegates[9] = IFacet.VERSION.selector;

        calls[10]     = IMidnightController.midnight_disableMake.selector;
        delegates[10] = IMidnightFacet.disableMake.selector;

        calls[11]     = IMidnightController.midnight_setRatifierAuthorization.selector;
        delegates[11] = IMidnightFacet.setRatifierAuthorization.selector;

        calls[12]     = IMidnightController.midnight_cancelOfferGroup.selector;
        delegates[12] = IMidnightFacet.cancelOfferGroup.selector;

        calls[13]     = IMidnightController.midnight_fundFill.selector;
        delegates[13] = IMidnightFacet.fundFill.selector;

        calls[14]     = IMidnightController.midnight_isCallbackAllowed.selector;
        delegates[14] = IMidnightFacet.isCallbackAllowed.selector;

        calls[15]     = IMidnightController.midnight_getStrategyBuyRateLimitKey.selector;
        delegates[15] = IMidnightFacet.getStrategyBuyRateLimitKey.selector;

        calls[16]     = IMidnightController.midnight_getStrategySellRateLimitKey.selector;
        delegates[16] = IMidnightFacet.getStrategySellRateLimitKey.selector;

        calls[17]     = IMidnightController.midnight_setStrategy.selector;
        delegates[17] = IMidnightFacet.setStrategy.selector;

        calls[18]     = IMidnightController.midnight_disableStrategy.selector;
        delegates[18] = IMidnightFacet.disableStrategy.selector;

        calls[19]     = IMidnightController.midnight_isStrategyEnabled.selector;
        delegates[19] = IMidnightFacet.isStrategyEnabled.selector;

        calls[20]     = IMidnightController.midnight_setTakeBuffer.selector;
        delegates[20] = IMidnightFacet.setTakeBuffer.selector;

        calls[21]     = IMidnightController.midnight_takeBuffer.selector;
        delegates[21] = IMidnightFacet.takeBuffer.selector;
    }

    // The periphery calls these two by selector, so they are pinned to literals, not derived.
    function test_midnightWiring_peripherySelectors() external view {
        assertEq(IMidnightController.midnight_fundFill.selector,          bytes4(0xfb9e2099));
        assertEq(IMidnightController.midnight_isCallbackAllowed.selector, bytes4(0x5c0f4590));

        assertEq(
            beacon.getDispatch(bytes4(0xfb9e2099)).delegateSelector,
            IMidnightFacet.fundFill.selector
        );
        assertEq(
            beacon.getDispatch(bytes4(0x5c0f4590)).delegateSelector,
            IMidnightFacet.isCallbackAllowed.selector
        );
    }

    // midnight_setDesignatedGroups and midnight_getDesignatedGroups.
    function test_midnightWiring_groupDesignationIsNotRouted() external {
        bytes4[2] memory removed = [bytes4(0x31903c7e), bytes4(0x87d2a293)];

        for (uint256 i; i < removed.length; ++i) {
            assertEq(beacon.getDispatch(removed[i]).facet, address(0));
        }

        vm.prank(admin);
        ( bool setOk, ) = controller.call(
            abi.encodeWithSelector(removed[0], bytes32("market"), bytes32("buy"), bytes32("sell"))
        );

        ( bool getOk, ) = controller.staticcall(
            abi.encodeWithSelector(removed[1], bytes32("market"))
        );

        assertFalse(setOk);
        assertFalse(getOk);
    }

    function test_midnightWiring_configSelectorsAndTopics() external pure {
        assertEq(IMidnightFacet.setMarketConfig.selector,               bytes4(0x82833598));
        assertEq(IMidnightController.midnight_setMarketConfig.selector, bytes4(0x459c1e5e));
        assertEq(IMidnightFacet.disableMake.selector,                   bytes4(0x4fe7507b));
        assertEq(IMidnightController.midnight_disableMake.selector,     bytes4(0x309df8e5));
        assertEq(IMidnightFacet.getMarketConfig.selector,               bytes4(0x6a6ae218));
        assertEq(IMidnightController.midnight_getMarketConfig.selector, bytes4(0x554fe8bb));

        assertEq(
            IMidnightFacet.MidnightMarketConfigSet.selector,
            0x284a24bcaff75572bcc183e25df42a627752d04ea48010f22d3412784815375d
        );
        assertEq(
            IMidnightFacet.MidnightMakeDisabled.selector,
            0xe52b976e8352922cbd082842e7bc4497979a5a01536c7ce29c79c3e74080720e
        );
    }

    function test_midnightWiring_strategySelectorsAndTopic() external pure {
        assertEq(IMidnightFacet.setStrategy.selector,                     bytes4(0xbaa82a34));
        assertEq(IMidnightController.midnight_setStrategy.selector,       bytes4(0x4f0abfe4));
        assertEq(IMidnightFacet.disableStrategy.selector,                 bytes4(0x98425ee1));
        assertEq(IMidnightController.midnight_disableStrategy.selector,   bytes4(0x65888b20));
        assertEq(IMidnightFacet.isStrategyEnabled.selector,               bytes4(0xea49ba97));
        assertEq(IMidnightController.midnight_isStrategyEnabled.selector, bytes4(0x8640b0fd));

        assertEq(
            IMidnightFacet.MidnightStrategySet.selector,
            0x0792fbfd61d328d854018d20d2c34e988b53befd7d8cc708d30fe0433e638cef
        );
    }

    function test_midnightWiring_previousConfigEntryPointsAreNotRouted() external {
        bytes4[6] memory removed = [
            bytes4(0xcc658cd0),
            bytes4(0xe22ea130),
            bytes4(0xffe4e7fb),
            bytes4(0x6809febb),
            bytes4(0xc3856ab0),
            bytes4(0xc86a7e61)
        ];

        for (uint256 i; i < removed.length; ++i) {
            assertEq(beacon.getDispatch(removed[i]).facet, address(0));

            vm.expectRevert(
                abi.encodeWithSelector(IController.CallSelectorNotWired.selector, removed[i])
            );
            vm.prank(admin);
            ( bool ok, ) = controller.call(abi.encodeWithSelector(removed[i]));
            ok;
        }
    }

    function test_midnightWiring_everyDeclaredPairIsInstalled() external view {
        ( bytes4[] memory calls, bytes4[] memory delegates ) = _expectedWires();

        IEnumerableIntegrations.Config memory config = beacon.getConfig(INTEGRATION);

        assertEq(config.facet,        facet);
        assertEq(config.wires.length, WIRE_COUNT);

        for (uint256 i; i < WIRE_COUNT; ++i) {
            IEnumerableIntegrations.Dispatch memory dispatch = beacon.getDispatch(calls[i]);

            assertEq(dispatch.facet,            facet);
            assertEq(dispatch.delegateSelector, delegates[i]);
        }
    }

    // buy/sell and the three key getters each share a signature with a sibling, so a swap compiles.
    function test_midnightWiring_selectorsAreDistinct() external view {
        IEnumerableIntegrations.Wire[] memory wires = beacon.getConfig(INTEGRATION).wires;

        assertEq(wires.length, WIRE_COUNT);

        for (uint256 i; i < wires.length; ++i) {
            for (uint256 j = i + 1; j < wires.length; ++j) {
                assertTrue(wires[i].callSelector     != wires[j].callSelector);
                assertTrue(wires[i].delegateSelector != wires[j].delegateSelector);
            }
        }
    }

    // The alias is the whole access-control story, so the bare facet selector must not dispatch.
    function test_midnightWiring_rawFacetSelectorsAreNotDispatched() external {
        ( , bytes4[] memory delegates ) = _expectedWires();

        for (uint256 i; i < WIRE_COUNT; ++i) {
            assertEq(beacon.getDispatch(delegates[i]).facet, address(0));
        }

        ( bool ok, ) = controller.call(abi.encodeWithSelector(IMidnightFacet.midnight.selector));

        assertFalse(ok);
    }

    function test_midnightWiring_aliasesDispatchThroughTheController() external view {
        assertEq(IMidnightController(controller).midnight_VERSION(),  "1.0.0");
        assertEq(IMidnightController(controller).midnight_midnight(), midnight);
    }

    // Midnight staticcalls isRatified, so a periphery ratifier can only read policy from here if
    // the dispatch itself is static-safe.
    function test_midnightWiring_policyViewsAnswerAStaticCall() external {
        Market memory market = Market({
            chainId          : block.chainid,
            midnight         : midnight,
            loanToken        : address(new MockERC20Decimals("Loan Token", "LOAN", 6)),
            collateralParams : new CollateralParams[](0),
            maturity         : block.timestamp + 180 days,
            rcfThreshold     : 0,
            enterGate        : address(0),
            liquidatorGate   : address(0)
        });

        bytes32 marketId = MidnightIdLib.toId(market);

        address callback = makeAddr("callback");

        IMidnightController alias_ = IMidnightController(controller);
        IRateLimits         limits = IRateLimits(IController(payable(controller)).rateLimits());

        bytes32 strategyKey = alias_.midnight_getStrategyBuyRateLimitKey(callback, marketId);
        bytes32 marketKey   = alias_.midnight_getBuyRateLimitKey(marketId);

        // setMarketConfig reads the market back from the venue, so it needs code and an answer.
        vm.etch(midnight, hex"00");
        vm.mockCall(
            midnight,
            abi.encodeWithSignature("toMarket(bytes32)", marketId),
            abi.encode(market)
        );

        address buffer = address(
            new MidnightTakeBuffer(midnight, IController(payable(controller)).proxy())
        );

        vm.startPrank(admin);
        alias_.midnight_setTakeBuffer(buffer);
        alias_.midnight_setMarketConfig(market, 1, 2, 0, 1, 0, 0, 1);
        alias_.midnight_setStrategy(callback, true);
        limits.setRateLimitData(strategyKey, 1, 0);
        limits.setRateLimitData(marketKey,   1, 0);
        vm.stopPrank();

        ( bool ok, bytes memory data ) = controller.staticcall(
            abi.encodeCall(IMidnightController.midnight_isCallbackAllowed, (marketId, callback, true))
        );

        assertTrue(ok);
        assertTrue(abi.decode(data, (bool)));

        ( ok, data ) = controller.staticcall(
            abi.encodeCall(IMidnightController.midnight_isStrategyEnabled, (callback))
        );

        assertTrue(ok);
        assertTrue(abi.decode(data, (bool)));
    }

}
