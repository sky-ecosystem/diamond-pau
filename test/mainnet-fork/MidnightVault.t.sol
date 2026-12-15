// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IERC20 } from "../../lib/forge-std/src/interfaces/IERC20.sol";

import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

import {
    CollateralParams,
    IMidnight,
    Market,
    Offer
} from "../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";

import {
    HashLib,
    OFFER_TYPEHASH
} from "../../lib/vault-v2/lib/midnight/src/ratifiers/libraries/HashLib.sol";

import { TickLib } from "../../lib/vault-v2/lib/midnight/src/libraries/TickLib.sol";

import { IVaultV2 }        from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import { IVaultV2Factory } from "../../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";

import {
    IMidnightAdapter,
    IMidnightAdapterBase
} from "../../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapter.sol";

import {
    IMidnightAdapterFactory
} from "../../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapterFactory.sol";

import {
    EIP712_DOMAIN_TYPEHASH,
    IMidnightAdapterPriceRatifierV1
} from "../../lib/vault-v2/src/adapters/midnight/ratifiers/interfaces/IMidnightAdapterPriceRatifierV1.sol";

import { IMidnightVaultController } from "../../src/facets/midnight-vault/IMidnightVaultController.sol";
import { IMidnightVaultFacet }      from "../../src/facets/midnight-vault/IMidnightVaultFacet.sol";
import { MidnightVaultFacet }       from "../../src/facets/midnight-vault/MidnightVaultFacet.sol";

import { IFacet } from "../../src/facets/IFacet.sol";

import { BeaconConfig } from "../../src/libraries/BeaconConfig.sol";

import { ForkTestBase } from "./ForkTestBase.t.sol";

interface IEvmVersionCheat {

    function setEvmVersion(string calldata evm) external;

}

interface ISetterRatifierLike {

    function setIsRootRatified(address maker, bytes32 root, bool newIsRootRatified) external;

}

interface IMidnightAdminLike {

    function setIsAuthorized(address authorized, bool newIsAuthorized, address onBehalf) external;

}

// Midnight reads `price()` as the loan-token value of one collateral token, scaled by 1e36.
contract MockOracle {

    uint256 public price;

    constructor(uint256 price_) {
        price = price_;
    }

    function setPrice(uint256 price_) external {
        price = price_;
    }

}

// `HashLib.hashOffer` split in two `abi.encode`s so it compiles without via-IR (every value is
// static, so the concatenation is byte-identical). Used only for the counterparty maker's offers on
// Morpho's deployed SetterRatifier.
library CounterpartyOfferHashLib {

    function hashOffer(Offer memory offer) internal pure returns (bytes32) {
        return keccak256(bytes.concat(
            abi.encode(
                OFFER_TYPEHASH,
                HashLib.hashMarket(offer.market),
                offer.buy,
                offer.maker,
                offer.start,
                offer.expiry,
                offer.tick,
                offer.group
            ),
            abi.encode(
                offer.callback,
                keccak256(offer.callbackData),
                offer.receiverIfMakerIsSeller,
                offer.ratifier,
                offer.reduceOnly,
                offer.maxUnits,
                offer.maxAssets,
                offer.continuousFeeCap
            )
        ));
    }

}

abstract contract MidnightVault_TestBase is ForkTestBase {

    // https://docs.morpho.org/get-started/resources/addresses/#morpho-midnight
    address internal constant MIDNIGHT        = 0x471686c42792F93528B000beF54bC10E3aa2045f;
    address internal constant SETTER_RATIFIER = 0xb72c416382c8A6399D0765CebfB032F040B00B3c;

    address internal constant VAULT_V2_FACTORY                   = 0xA1D94F746dEfa1928926b84fB2596c06926C0405;
    address internal constant MIDNIGHT_ADAPTER_FACTORY           = 0xBE0D5e9092274210e12482F709B14782E0769699;
    address internal constant MIDNIGHT_ADAPTER_PRICE_RATIFIER_V1 = 0x5d0c11c0A93a612D84c01542E6540077bC4837E6;

    uint256 internal constant LLTV               = 0.86e18;
    uint256 internal constant LIQUIDATION_CURSOR = 0.3e18;

    uint16 internal constant TICK_97 = 4048;  // ~0.97, a multiple of the default spacing (4)
    uint16 internal constant TICK_98 = 4152;  // ~0.98
    uint16 internal constant TICK_99 = 4384;  // ~0.99

    uint32 internal constant MAX_CONTINUOUS_FEE = uint32(uint256(0.01e18) / uint256(365 days));

    uint256 internal constant MATURITY_PERIOD = 180 days;

    uint256 internal constant MAX_MAX_RATE = 200e16 / uint256(365 days);  // Vault V2's ceiling

    IMidnight internal midnight = IMidnight(MIDNIGHT);

    IMidnightVaultController internal controller;

    address internal vaultFactory;
    address internal adapterFactory;
    address internal priceRatifier;

    IVaultV2         internal vaultV2;
    IMidnightAdapter internal adapter;

    IERC20     internal loanToken = IERC20(Ethereum.USDC);
    IERC20     internal weth      = IERC20(Ethereum.WETH);
    MockOracle internal oracle;

    address internal maker    = makeAddr("maker");     // collateralized counterparty
    address internal lender   = makeAddr("lender");    // cash-only counterparty
    address internal sentinel = makeAddr("sentinel");  // vault sentinel, not the Planner

    Market  internal market;
    bytes32 internal marketId;

    bytes32 internal buyKey;
    bytes32 internal sellKey;
    bytes32 internal withdrawKey;

    uint256 internal constant RATE_LIMIT = 5_000_000e6;
    uint256 internal constant DEPOSIT    = 10_000_000e6;

    uint256 internal nonce;

    function _getBlock() internal pure override returns (uint256) {
        return 26620000;  // December 2026, after Morpho deployed the Midnight adapter stack (26608736)
    }

    function setUp() public virtual override {
        super.setUp();

        // Midnight's health check uses CLZ, which needs an Osaka EVM to execute on the fork.
        IEvmVersionCheat(address(vm)).setEvmVersion("osaka");

        controller = IMidnightVaultController(address(mainnetController));

        _deployMorpho();
        _createMarket();
        _createVaultAndAdapter();
        _onboardFacet();
        _configurePAU();

        // The proxy enters the vault through the existing ERC4626Facet.
        deal(address(loanToken), address(almProxy), DEPOSIT);

        vm.prank(allocator);
        mainnetController.erc4626_deposit(address(vaultV2), DEPOSIT, 0);

        assertEq(loanToken.balanceOf(address(vaultV2)), DEPOSIT);
    }

    /**********************************************************************************************/
    /*** Setup helpers                                                                          ***/
    /**********************************************************************************************/

    function _deployMorpho() internal {
        // Morpho's canonical mainnet deployments (docs.morpho.org/developers/contracts/addresses).
        vaultFactory   = VAULT_V2_FACTORY;
        adapterFactory = MIDNIGHT_ADAPTER_FACTORY;
        priceRatifier  = MIDNIGHT_ADAPTER_PRICE_RATIFIER_V1;

        assertEq(IMidnightAdapterFactory(adapterFactory).midnight(), MIDNIGHT);

        vm.label(vaultFactory,   "VaultV2Factory");
        vm.label(adapterFactory, "MidnightAdapterFactory");
        vm.label(priceRatifier,  "MidnightAdapterPriceRatifierV1");
        vm.label(MIDNIGHT,       "Midnight");
    }

    function _createMarket() internal {
        oracle = new MockOracle(1e36 * 1e6 / 1e18);  // 1 WETH is worth 1 USDC: collateral is plenty

        market.chainId   = block.chainid;
        market.midnight  = MIDNIGHT;
        market.loanToken = address(loanToken);
        market.maturity  = block.timestamp + MATURITY_PERIOD;

        market.collateralParams.push(CollateralParams({
            token             : address(weth),
            lltv              : LLTV,
            liquidationCursor : LIQUIDATION_CURSOR,
            oracle            : address(oracle)
        }));

        marketId = midnight.touchMarket(market);

        deal(address(loanToken), maker,  100_000_000e6);
        deal(address(weth),      maker,  100_000_000e18);
        deal(address(loanToken), lender, 100_000_000e6);

        vm.startPrank(maker);
        IMidnightAdminLike(MIDNIGHT).setIsAuthorized(SETTER_RATIFIER, true, maker);
        loanToken.approve(MIDNIGHT, type(uint256).max);
        weth.approve(MIDNIGHT, type(uint256).max);
        midnight.supplyCollateral(market, 0, 100_000_000e18, maker);
        vm.stopPrank();

        vm.prank(lender);
        loanToken.approve(MIDNIGHT, type(uint256).max);
    }

    function _createVaultAndAdapter() internal {
        vaultV2 = IVaultV2(IVaultV2Factory(vaultFactory).createVaultV2(
            Ethereum.SPARK_PROXY, address(loanToken), bytes32("pau-midnight")
        ));

        adapter = IMidnightAdapter(IMidnightAdapterFactory(adapterFactory).createMidnightAdapter(
            address(vaultV2), new uint256[](0), address(0), bytes32("pau-midnight")
        ));

        vm.label(address(vaultV2), "VaultV2");
        vm.label(address(adapter), "MidnightAdapter");

        vm.startPrank(Ethereum.SPARK_PROXY);

        // Governance is owner and curator. The ALMProxy is the only external allocator; the adapter
        // is an allocator too, which it needs to allocate inside its own buy callback.
        vaultV2.setCurator(Ethereum.SPARK_PROXY);
        vaultV2.setIsSentinel(sentinel, true);

        _vaultTimelocked(abi.encodeCall(IVaultV2.setIsAllocator, (address(almProxy), true)));
        _vaultTimelocked(abi.encodeCall(IVaultV2.setIsAllocator, (address(adapter), true)));
        _vaultTimelocked(abi.encodeCall(IVaultV2.addAdapter, (address(adapter))));

        bytes[] memory idData = new bytes[](3);
        idData[0] = abi.encode("this", address(adapter));
        idData[1] = abi.encode(
            "collateralParams/rcfThreshold/liquidatorGate/enterGate",
            market.collateralParams,
            market.rcfThreshold,
            market.liquidatorGate,
            market.enterGate
        );
        idData[2] = abi.encode("collateralToken", address(weth));

        bytes32[] memory ids = adapter.ids(market);

        for (uint256 i; i < idData.length; ++i) {
            assertEq(keccak256(idData[i]), ids[i]);

            _vaultTimelocked(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData[i], 50_000_000e6)));
            _vaultTimelocked(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData[i], WAD)));
        }

        // Adapter guardrails, a second line behind the facet's per-market bounds.
        _adapterTimelocked(abi.encodeCall(IMidnightAdapterBase.increaseMaxMarkets,     (10)));
        _adapterTimelocked(abi.encodeCall(IMidnightAdapterBase.increaseMaxTtm,         (365 days)));
        _adapterTimelocked(abi.encodeCall(IMidnightAdapterBase.increaseMaxNetSellRate, (0.2e18 / uint256(365 days))));

        vm.stopPrank();
    }

    function _vaultTimelocked(bytes memory data) internal {
        vaultV2.submit(data);
        ( bool success, ) = address(vaultV2).call(data);
        assertTrue(success);
    }

    function _adapterTimelocked(bytes memory data) internal {
        adapter.submit(data);
        ( bool success, ) = address(adapter).call(data);
        assertTrue(success);
    }

    function _onboardFacet() internal {
        address facet = address(new MidnightVaultFacet(MIDNIGHT, adapterFactory, vaultFactory));

        vm.label(facet, "MidnightVaultFacet");

        vm.startPrank(Ethereum.PAUSE_PROXY);
        BeaconConfig.setMidnightVaultIntegration(address(beacon), facet);
        vm.stopPrank();

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = "MIDNIGHT_VAULT_FACET";

        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.updateIntegrations(ids);
    }

    function _defaultConfig() internal pure returns (IMidnightVaultFacet.MarketConfig memory) {
        return IMidnightVaultFacet.MarketConfig({
            maxBuyTick       : TICK_99,
            minSellTick      : TICK_98,
            minBuyYield      : 1_00,   // 1% a year
            maxSellYield     : 10_00,  // 10% a year
            maxContinuousFee : MAX_CONTINUOUS_FEE,
            maxOfferDuration : 1 days,
            maxLossFactor    : 0
        });
    }

    function _configurePAU() internal {
        buyKey      = controller.midnightVault_getBuyRateLimitKey(address(adapter), marketId);
        sellKey     = controller.midnightVault_getSellRateLimitKey(address(adapter), marketId);
        withdrawKey = controller.midnightVault_getWithdrawRateLimitKey(address(adapter), marketId);

        vm.startPrank(Ethereum.SPARK_PROXY);

        controller.midnightVault_setMarketConfig(address(adapter), market, _defaultConfig());
        controller.midnightVault_setSubRatifier(address(adapter), priceRatifier, true);
        controller.midnightVault_setMaxRate(address(adapter), MAX_MAX_RATE);

        rateLimits.setRateLimitData(buyKey,      RATE_LIMIT, RATE_LIMIT / 1 days);
        rateLimits.setRateLimitData(sellKey,     RATE_LIMIT, RATE_LIMIT / 1 days);
        rateLimits.setRateLimitData(withdrawKey, RATE_LIMIT, RATE_LIMIT / 1 days);

        rateLimits.setRateLimitData(
            mainnetController.erc4626_getDepositRateLimitKey(address(vaultV2), address(loanToken)),
            DEPOSIT,
            DEPOSIT / 1 days
        );
        rateLimits.setRateLimitData(
            mainnetController.erc4626_getWithdrawRateLimitKey(address(vaultV2)),
            DEPOSIT,
            DEPOSIT / 1 days
        );

        mainnetController.erc4626_setMaxExchangeRate(
            address(vaultV2), vaultV2.previewDeposit(1e6), 1.1e6
        );

        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** Counterparty offers (Morpho's deployed SetterRatifier)                                 ***/
    /**********************************************************************************************/

    function _counterpartyOffer(bool buy, uint256 tick, uint256 maxUnits)
        internal
        returns (Offer memory offer)
    {
        offer = Offer({
            market                  : market,
            buy                     : buy,
            maker                   : maker,
            start                   : 0,
            expiry                  : block.timestamp + 1 days,
            tick                    : tick,
            group                   : bytes32(++nonce),
            callback                : address(0),
            callbackData            : new bytes(0),
            receiverIfMakerIsSeller : buy ? address(0) : maker,
            ratifier                : SETTER_RATIFIER,
            reduceOnly              : false,
            maxUnits                : uint128(maxUnits),
            maxAssets               : 0,
            continuousFeeCap        : type(uint256).max
        });

        vm.prank(maker);
        ISetterRatifierLike(SETTER_RATIFIER).setIsRootRatified(
            maker, CounterpartyOfferHashLib.hashOffer(offer), true
        );
    }

    function _counterpartyRatifierData(Offer memory offer) internal pure returns (bytes memory) {
        return abi.encode(CounterpartyOfferHashLib.hashOffer(offer), uint256(0), new bytes32[](0));
    }

    function _take(Offer memory offer, uint256 units, uint256 assetsBound) internal returns (uint256) {
        vm.prank(allocator);
        return controller.midnightVault_take(
            address(adapter), offer, _counterpartyRatifierData(offer), units, assetsBound
        );
    }

    // Buys `units` from the counterparty at TICK_98 so the exit paths have a position.
    function _seedCredit(uint256 units) internal returns (uint256) {
        return _take(_counterpartyOffer(false, TICK_98, units), units, type(uint256).max);
    }

    /**********************************************************************************************/
    /*** Adapter (PAU) maker offers                                                             ***/
    /**********************************************************************************************/

    function _adapterOffer(bool buy, uint256 tick, uint256 maxUnits)
        internal
        returns (Offer memory offer)
    {
        offer = Offer({
            market                  : market,
            buy                     : buy,
            maker                   : address(adapter),
            start                   : 0,
            expiry                  : block.timestamp + 1 hours,
            tick                    : tick,
            group                   : keccak256(abi.encode("pau-group", ++nonce)),
            callback                : address(adapter),
            callbackData            : buy ? abi.encode(address(0), bytes(""), address(0)) : new bytes(0),
            receiverIfMakerIsSeller : buy ? address(0) : address(adapter),
            ratifier                : address(adapter),
            reduceOnly              : !buy,
            maxUnits                : uint128(maxUnits),
            maxAssets               : 0,
            continuousFeeCap        : MAX_CONTINUOUS_FEE
        });
    }

    function _ratify(Offer memory offer) internal returns (bytes32) {
        vm.prank(allocator);
        return controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function _adapterRatifierData(bytes32 root) internal view returns (bytes memory) {
        return abi.encode(priceRatifier, abi.encode(root, uint256(0), new bytes32[](0), address(0)));
    }

    // The collateralized counterparty sells units into the adapter's buy offer.
    function _fillAdapterBuy(Offer memory offer, bytes32 root, uint256 units)
        internal
        returns (uint256 buyerAssets)
    {
        vm.prank(maker);
        ( buyerAssets, ) = midnight.take(offer, _adapterRatifierData(root), units, maker, maker, address(0), "");
    }

    // The cash-only counterparty buys units from the adapter's sell offer.
    function _fillAdapterSell(Offer memory offer, bytes32 root, uint256 units)
        internal
        returns (uint256 sellerAssets)
    {
        vm.prank(lender);
        ( , sellerAssets ) = midnight.take(offer, _adapterRatifierData(root), units, lender, address(0), address(0), "");
    }

    /**********************************************************************************************/
    /*** Views                                                                                  ***/
    /**********************************************************************************************/

    function _idle() internal view returns (uint256) {
        return loanToken.balanceOf(address(vaultV2));
    }

    function _credit() internal view returns (uint256 credit) {
        ( credit, , ) = midnight.updatePositionView(market, marketId, address(adapter));
    }

    function _limit(bytes32 key) internal view returns (uint256) {
        return rateLimits.getCurrentRateLimit(key);
    }

    // Craters the collateral price and liquidates repaying and seizing nothing, which writes the
    // counterparty's bad debt off against every lender. The price then recovers; the loss does not.
    function _slash() internal {
        oracle.setPrice(oracle.price() / 1_000_000_000);

        vm.prank(makeAddr("liquidator"));
        midnight.liquidate(market, 0, 0, 0, maker, false, makeAddr("liquidator"), address(0), "");

        oracle.setPrice(oracle.price() * 1_000_000_000);

        assertGt(midnight.lossFactor(marketId), 0);
    }

}

/**************************************************************************************************/
/*** 1. The proxy is the only way in: every allocator power is behind the facet                ***/
/**************************************************************************************************/

contract MidnightVault_ClosureTests is MidnightVault_TestBase {

    function test_vaultAllocatorsAreOnlyProxyAndAdapter() public view {
        assertTrue(vaultV2.isAllocator(address(almProxy)));
        assertTrue(vaultV2.isAllocator(address(adapter)));

        assertFalse(vaultV2.isAllocator(allocator));
        assertFalse(vaultV2.isAllocator(Ethereum.SPARK_PROXY));
    }

    function test_plannerCannotReachVaultAllocatorFunctions() public {
        vm.startPrank(allocator);

        vm.expectRevert();
        vaultV2.allocate(address(adapter), "", 1);

        vm.expectRevert();
        vaultV2.deallocate(address(adapter), abi.encode(market), 1);

        vm.expectRevert();
        vaultV2.setLiquidityAdapterAndData(address(adapter), "");

        vm.expectRevert();
        vaultV2.setMaxRate(0);

        vm.stopPrank();
    }

    function test_plannerCannotReachAdapterAllocatorFunctions() public {
        Offer memory offer = _counterpartyOffer(false, TICK_98, 1_000e6);

        vm.startPrank(allocator);

        vm.expectRevert(IMidnightAdapterBase.NotAuthorized.selector);
        adapter.take(offer, _counterpartyRatifierData(offer), 1_000e6, abi.encode(address(0), bytes(""), address(0)));

        vm.expectRevert(IMidnightAdapterBase.NotAuthorized.selector);
        adapter.setIsSubRatifier(makeAddr("rogueRatifier"), true);

        vm.expectRevert(IMidnightAdapterBase.NotAuthorized.selector);
        adapter.setConsumed(bytes32(uint256(1)), type(uint128).max);

        vm.stopPrank();
    }

    function test_plannerCannotRatifyDirectly() public {
        bytes32 root = keccak256("any root");

        // Neither as itself, nor on behalf of the proxy: the proxy never authorizes anyone on Midnight.
        vm.startPrank(allocator);

        vm.expectRevert(IMidnightAdapterPriceRatifierV1.Unauthorized.selector);
        IMidnightAdapterPriceRatifierV1(priceRatifier).setIsRootRatified(address(adapter), root, true, allocator);

        vm.expectRevert(IMidnightAdapterPriceRatifierV1.Unauthorized.selector);
        IMidnightAdapterPriceRatifierV1(priceRatifier).setIsRootRatified(
            address(adapter), root, true, address(almProxy)
        );

        vm.stopPrank();

        assertFalse(midnight.isAuthorized(address(almProxy), allocator));
    }

    function test_plannerKeySignatureCannotRatify() public {
        ( address planner, uint256 plannerKey ) = makeAddrAndKey("plannerKey");

        // Even a key that holds ALLOCATOR_ROLE on the PAU is not a vault allocator, and the proxy,
        // which is, is a contract and cannot sign.
        vm.prank(allocatorAdmin);
        accessControls.grantRole(ALLOCATOR_ROLE, planner);

        bytes32 root     = keccak256("any root");
        uint256 deadline = block.timestamp + 1 hours;

        bytes32 hashStruct = keccak256(abi.encode(
            HashLib.priceRatifierV1OfferTreeTypeHash(0), address(adapter), root, true, uint128(0), deadline
        ));

        bytes32 digest = keccak256(bytes.concat(
            "\x19\x01", IMidnightAdapterPriceRatifierV1(priceRatifier).DOMAIN_SEPARATOR(), hashStruct
        ));

        ( uint8 v, bytes32 r, bytes32 s ) = vm.sign(plannerKey, digest);

        vm.prank(planner);
        vm.expectRevert(IMidnightAdapterPriceRatifierV1.Unauthorized.selector);
        IMidnightAdapterPriceRatifierV1(priceRatifier).setIsRootRatifiedWithSig(
            address(adapter), root, 0, true, 0, deadline, v, r, s
        );
    }

    function test_plannerCannotCallAdminFunctions() public {
        vm.startPrank(allocator);

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, allocator, DEFAULT_ADMIN_ROLE
        ));
        controller.midnightVault_setMarketConfig(address(adapter), market, _defaultConfig());

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, allocator, DEFAULT_ADMIN_ROLE
        ));
        controller.midnightVault_setSubRatifier(address(adapter), makeAddr("rogueRatifier"), true);

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, allocator, DEFAULT_ADMIN_ROLE
        ));
        controller.midnightVault_setMaxRate(address(adapter), 0);

        vm.stopPrank();
    }

    function test_strangerCannotCallAllocatorFunctions() public {
        address stranger = makeAddr("stranger");

        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        vm.startPrank(stranger);

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, stranger, ALLOCATOR_ROLE
        ));
        controller.midnightVault_take(address(adapter), offer, "", 1, 0);

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, stranger, ALLOCATOR_ROLE
        ));
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, stranger, ALLOCATOR_ROLE
        ));
        controller.midnightVault_withdrawToVault(address(adapter), market, 1);

        vm.expectRevert(abi.encodeWithSelector(
            IFacet.AccessControlUnauthorizedAccount.selector, stranger, ALLOCATOR_ROLE
        ));
        controller.midnightVault_cancelOffer(address(adapter), offer.group);

        vm.stopPrank();
    }

    function test_untrustedAdapterRejected() public {
        // A look-alike adapter deployed outside the trusted factory.
        address rogue = makeAddr("rogueAdapter");

        vm.prank(Ethereum.SPARK_PROXY);
        vm.expectRevert("MidnightVaultFacet/adapter-not-trusted");
        controller.midnightVault_setMarketConfig(rogue, market, _defaultConfig());
    }

}

/**************************************************************************************************/
/*** 2. Taker legs, end to end with ERC4626Facet                                               ***/
/**************************************************************************************************/

contract MidnightVault_TakerTests is MidnightVault_TestBase {

    function test_takerBuy() public {
        uint256 units = 1_000_000e6;

        Offer memory offer = _counterpartyOffer(false, TICK_98, units);

        uint256 assets = _take(offer, units, 990_000e6);

        assertGt(assets, 0);
        assertLe(assets, units);
        assertEq(_idle(),                DEPOSIT - assets);
        assertEq(_credit(),              units);
        assertEq(_limit(buyKey),         RATE_LIMIT - assets);
        assertEq(_limit(sellKey),        RATE_LIMIT);
        assertEq(midnight.debt(marketId, address(adapter)), 0);

        // The adapter values the credit at what it paid and amortizes it towards par. (The vault's
        // own share price cannot be read moving here: Vault V2 keeps `firstTotalAssets` in transient
        // storage and a Foundry test is one transaction, so it never re-accrues within a test.)
        // Rates are rounded down, which accrues a few wei early.
        assertApproxEqAbs(adapter.realAssets(), assets, 10);

        skip(30 days);

        assertGt(adapter.realAssets(), assets);
        assertLt(adapter.realAssets(), units);
    }

    function test_takerBuy_priceAboveCeiling() public {
        Offer memory offer = _counterpartyOffer(false, TICK_99 + 4, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/buy-price-too-high");
        _take(offer, 1_000e6, type(uint256).max);
    }

    function test_takerBuy_yieldBelowFloor() public {
        IMidnightVaultFacet.MarketConfig memory config = _defaultConfig();
        config.minBuyYield = 5_00;  // 5% over ~180 days caps the price at ~0.976 < TICK_98

        vm.prank(Ethereum.SPARK_PROXY);
        controller.midnightVault_setMarketConfig(address(adapter), market, config);

        Offer memory offer = _counterpartyOffer(false, TICK_98, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/buy-price-too-high");
        _take(offer, 1_000e6, type(uint256).max);
    }

    function test_takerBuy_maxAssetsInExceeded() public {
        Offer memory offer = _counterpartyOffer(false, TICK_98, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/max-assets-in-exceeded");
        _take(offer, 1_000e6, 900e6);
    }

    function test_takerBuy_rateLimited() public {
        uint256 units = 6_000_000e6;  // ~5.88m assets at 0.98 > 5m limit

        Offer memory offer = _counterpartyOffer(false, TICK_98, units);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        _take(offer, units, type(uint256).max);
    }

    function test_takerBuy_continuousFeeTooHigh() public {
        IMidnightVaultFacet.MarketConfig memory config = _defaultConfig();
        config.maxContinuousFee = 0;

        vm.prank(Ethereum.SPARK_PROXY);
        controller.midnightVault_setMarketConfig(address(adapter), market, config);

        if (midnight.continuousFee(marketId) == 0) {
            vm.prank(midnight.configurator());
            midnight.setFeeSetter(address(this));
            midnight.setMarketContinuousFee(marketId, MAX_CONTINUOUS_FEE);
        }

        Offer memory offer = _counterpartyOffer(false, TICK_98, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/continuous-fee-too-high");
        _take(offer, 1_000e6, type(uint256).max);
    }

    function test_takerBuy_lossFactorTooHigh() public {
        _seedCredit(1_000_000e6);
        _slash();

        Offer memory offer = _counterpartyOffer(false, TICK_98, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/loss-factor-too-high");
        _take(offer, 1_000e6, type(uint256).max);
    }

    function test_takerSell() public {
        uint256 units = 1_000_000e6;

        uint256 paid = _seedCredit(units);

        Offer memory offer = _counterpartyOffer(true, TICK_99, units);

        uint256 idleBefore = _idle();

        uint256 received = _take(offer, units / 2, 1);

        assertGt(received, units / 2 * 98 / 100);
        assertEq(_idle(),          idleBefore + received);
        assertEq(_credit(),        units - units / 2);
        assertEq(_limit(sellKey),  RATE_LIMIT - received);
        assertEq(_limit(buyKey),   RATE_LIMIT - paid);  // an exit does not refill entry room
    }

    function test_takerSell_priceBelowFloor() public {
        _seedCredit(1_000_000e6);

        Offer memory offer = _counterpartyOffer(true, TICK_97, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/sell-price-too-low");
        _take(offer, 1_000e6, 1);
    }

    function test_takerSell_minAssetsOutRequired() public {
        _seedCredit(1_000_000e6);

        Offer memory offer = _counterpartyOffer(true, TICK_99, 1_000e6);

        vm.expectRevert("MidnightVaultFacet/min-assets-out-not-set");
        _take(offer, 1_000e6, 0);
    }

    function test_takerSell_cannotOpenDebt() public {
        // Selling with no credit would be a borrow; the adapter has no collateral, so Midnight's
        // health check refuses it before the facet's own debt check is reached.
        Offer memory offer = _counterpartyOffer(true, TICK_99, 1_000e6);

        vm.expectRevert();
        _take(offer, 1_000e6, 1);
    }

    function test_withdrawToVault_thenERC4626Withdraw() public {
        uint256 units = 1_000_000e6;

        _seedCredit(units);

        // The borrower repays early, which makes the repaid units withdrawable at par.
        vm.prank(maker);
        midnight.repay(market, units, maker, address(0), "");

        uint256 idleBefore = _idle();

        vm.prank(allocator);
        controller.midnightVault_withdrawToVault(address(adapter), market, units);

        assertEq(_idle(),             idleBefore + units);
        assertEq(_credit(),           0);
        assertEq(_limit(withdrawKey), RATE_LIMIT - units);

        // The proxy leaves the vault through the existing ERC4626Facet.
        uint256 proxyBefore = loanToken.balanceOf(address(almProxy));

        vm.prank(allocator);
        mainnetController.erc4626_withdraw(address(vaultV2), units, type(uint256).max);

        assertEq(loanToken.balanceOf(address(almProxy)), proxyBefore + units);
    }

    function test_withdrawToVault_rateLimited() public {
        _seedCredit(4_000_000e6);

        vm.prank(maker);
        midnight.repay(market, 4_000_000e6, maker, address(0), "");

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(withdrawKey, 1_000_000e6, 0);

        vm.prank(allocator);
        vm.expectRevert("RateLimits/rate-limit-exceeded");
        controller.midnightVault_withdrawToVault(address(adapter), market, 2_000_000e6);
    }

}

/**************************************************************************************************/
/*** 3. Maker legs: metered at ratification, refunded on cancel                                ***/
/**************************************************************************************************/

contract MidnightVault_MakerTests is MidnightVault_TestBase {

    function test_makerBuy_ratifyFillCancelRefund() public {
        uint256 size = 1_000_000e6;

        Offer memory offer = _adapterOffer(true, TICK_98, size);

        bytes32 root = _ratify(offer);

        // The whole size is debited at ratification.
        assertEq(_limit(buyKey), RATE_LIMIT - size);

        IMidnightVaultFacet.MakerOffer memory record =
            controller.midnightVault_getOffer(address(adapter), offer.group);

        assertEq(record.root, root);
        assertEq(record.size, size);
        assertTrue(record.active);
        assertTrue(record.buy);

        // A third party fills 400k units from its own transaction: no PAU call in the stack.
        uint256 idleBefore = _idle();

        uint256 buyerAssets = _fillAdapterBuy(offer, root, 400_000e6);

        assertGt(buyerAssets, 0);
        assertEq(_idle(),   idleBefore - buyerAssets);
        assertEq(_credit(), 400_000e6);

        // The fill itself did not touch the rate limit.
        assertEq(_limit(buyKey), RATE_LIMIT - size);

        vm.prank(allocator);
        uint256 refund = controller.midnightVault_cancelOffer(address(adapter), offer.group);

        assertEq(refund,         600_000e6);
        assertEq(_limit(buyKey), RATE_LIMIT - 400_000e6);

        assertFalse(controller.midnightVault_getOffer(address(adapter), offer.group).active);
        assertFalse(IMidnightAdapterPriceRatifierV1(priceRatifier).isRootRatified(address(adapter), root));

        // The offer is dead.
        vm.prank(maker);
        vm.expectRevert();
        midnight.take(offer, _adapterRatifierData(root), 1e6, maker, maker, address(0), "");
    }

    function test_makerBuy_fullyFilled_noRefund() public {
        uint256 size = 100_000e6;

        Offer memory offer = _adapterOffer(true, TICK_98, size);

        bytes32 root = _ratify(offer);

        _fillAdapterBuy(offer, root, size);

        // Fully consumed: nothing more can fill.
        vm.prank(maker);
        vm.expectRevert();
        midnight.take(offer, _adapterRatifierData(root), 1e6, maker, maker, address(0), "");

        vm.prank(allocator);
        assertEq(controller.midnightVault_cancelOffer(address(adapter), offer.group), 0);

        assertEq(_limit(buyKey), RATE_LIMIT - size);
    }

    function test_makerSell_ratifyFillCancel() public {
        uint256 units = 1_000_000e6;

        _seedCredit(units);

        uint256 sellBefore = _limit(sellKey);

        Offer memory offer = _adapterOffer(false, TICK_99, 500_000e6);

        bytes32 root = _ratify(offer);

        assertEq(_limit(sellKey), sellBefore - 500_000e6);

        uint256 idleBefore = _idle();

        uint256 sellerAssets = _fillAdapterSell(offer, root, 200_000e6);

        // The proceeds land in the vault's idle assets inside the third party's transaction.
        assertGt(sellerAssets, 200_000e6 * 98 / 100);
        assertEq(_idle(),   idleBefore + sellerAssets);
        assertEq(_credit(), units - 200_000e6);

        vm.prank(allocator);
        assertEq(controller.midnightVault_cancelOffer(address(adapter), offer.group), 300_000e6);

        assertEq(_limit(sellKey), sellBefore - 200_000e6);
    }

    function test_makerBuy_rateLimitedAtRatification() public {
        Offer memory offer = _adapterOffer(true, TICK_98, RATE_LIMIT + 1);

        vm.prank(allocator);
        vm.expectRevert("RateLimits/rate-limit-exceeded");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsOtherFundingSource() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        // Funding from another Midnight market on the same adapter.
        offer.callbackData = abi.encode(address(adapter), abi.encode(market), address(0));

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/invalid-callback-data");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsLongWindow() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);
        offer.expiry = block.timestamp + 1 days + 1;

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/offer-window-too-long");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsPriceAboveCeiling() public {
        Offer memory offer = _adapterOffer(true, TICK_99 + 4, 1_000e6);

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/buy-price-too-high");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsSellBelowFloor() public {
        _seedCredit(1_000_000e6);

        Offer memory offer = _adapterOffer(false, TICK_97, 1_000e6);

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/sell-price-too-low");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsContinuousFeeCapAboveConfig() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);
        offer.continuousFeeCap = uint256(MAX_CONTINUOUS_FEE) + 1;

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/continuous-fee-cap-too-high");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsBuyAfterLoss() public {
        _seedCredit(1_000_000e6);
        _slash();

        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/loss-factor-too-high");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsGroupReuse() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        _ratify(offer);

        offer.tick = TICK_97;

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/group-used");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    function test_ratify_rejectsSubRatifierNotEnabled() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/sub-ratifier-not-enabled");
        controller.midnightVault_ratifyOffer(address(adapter), makeAddr("rogueRatifier"), offer, address(0));
    }

    function test_ratify_rejectsWrongShape() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);
        offer.maxAssets = 1_000e6;  // both caps set

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/invalid-offer-size");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));

        offer = _adapterOffer(false, TICK_99, 1_000e6);
        offer.reduceOnly = false;

        vm.prank(allocator);
        vm.expectRevert("MidnightVaultFacet/invalid-reduce-only");
        controller.midnightVault_ratifyOffer(address(adapter), priceRatifier, offer, address(0));
    }

    // Revoking the Planner does not kill a resting offer, but its whole size is already metered,
    // its window is bounded, and a vault sentinel (not the Planner) can kill it at once.
    function test_revokedPlanner_restingOfferBoundedAndSentinelKills() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000_000e6);

        bytes32 root = _ratify(offer);

        // The Administered Agent's revoker, in production.
        vm.prank(allocatorAdmin);
        accessControls.revokeRole(ALLOCATOR_ROLE, allocator);

        assertFalse(accessControls.hasRole(ALLOCATOR_ROLE, allocator));

        _fillAdapterBuy(offer, root, 100_000e6);

        assertEq(_limit(buyKey), RATE_LIMIT - 1_000_000e6);

        vm.prank(sentinel);
        IMidnightAdapterPriceRatifierV1(priceRatifier).setIsRootRatified(address(adapter), root, false, sentinel);

        vm.prank(maker);
        vm.expectRevert();
        midnight.take(offer, _adapterRatifierData(root), 1e6, maker, maker, address(0), "");

        // A sentinel can never ratify.
        vm.prank(sentinel);
        vm.expectRevert(IMidnightAdapterPriceRatifierV1.Unauthorized.selector);
        IMidnightAdapterPriceRatifierV1(priceRatifier).setIsRootRatified(address(adapter), root, true, sentinel);
    }

    function test_expiredOfferCannotFill() public {
        Offer memory offer = _adapterOffer(true, TICK_98, 1_000e6);

        bytes32 root = _ratify(offer);

        skip(1 hours + 1);

        vm.prank(maker);
        vm.expectRevert();
        midnight.take(offer, _adapterRatifierData(root), 1e6, maker, maker, address(0), "");
    }

}
