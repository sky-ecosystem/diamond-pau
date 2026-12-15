// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IMidnight, Market, Offer } from "../../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import { IdLib }                    from "../../../lib/vault-v2/lib/midnight/src/libraries/IdLib.sol";
import { MAX_TICK, TickLib }        from "../../../lib/vault-v2/lib/midnight/src/libraries/TickLib.sol";

import { makeAddressBytes32Key } from "../../libraries/RateLimitHelpers.sol";

import { IALMProxy } from "../../interfaces/IALMProxy.sol";

import { IFacet } from "../IFacet.sol";

import { Facet } from "../Facet.sol";

import { IMidnightVaultFacet }  from "./IMidnightVaultFacet.sol";
import { MidnightOfferHashLib } from "./MidnightOfferHashLib.sol";

interface IERC20Like {

    function balanceOf(address owner) external view returns (uint256);

}

interface IMidnightAdapterLike {

    function asset() external view returns (address);

    function midnight() external view returns (address);

    function parentVault() external view returns (address);

    function setConsumed(bytes32 group, uint128 amount) external;

    function setIsSubRatifier(address subRatifier, bool newIsSubRatifier) external;

    function take(
        Offer memory offer,
        bytes calldata ratifierData,
        uint256 units,
        bytes calldata takerCallbackData
    ) external returns (uint256 buyerAssets, uint256 sellerAssets);

}

interface IMidnightAdapterFactoryLike {

    function isCreated(address account) external view returns (bool);

}

interface IVaultV2FactoryLike {

    function isVaultV2(address account) external view returns (bool);

}

interface IVaultV2Like {

    function deallocate(address adapter, bytes memory data, uint256 assets) external;

    function setMaxRate(uint256 newMaxRate) external;

}

interface ISubRatifierLike {

    function setIsRootRatified(address maker, bytes32 root, bool newIsRootRatified, address onBehalf)
        external
        returns (bytes32);

}

contract MidnightVaultFacet is IMidnightVaultFacet, Facet {

    /**********************************************************************************************/
    /*** Facet Storage Domain                                                                   ***/
    /**********************************************************************************************/

    /// @custom:storage-location erc7201:sky.pau.storage.MidnightVaultFacet.v1
    struct FacetStorage {
        mapping(address adapter => mapping(bytes32 marketId => MarketConfig)) marketConfigs;
        mapping(address adapter => mapping(address subRatifier => bool)) subRatifiers;
        mapping(address adapter => mapping(bytes32 group => MakerOffer)) offers;
    }

    // keccak256(abi.encode(uint256(keccak256("sky.pau.storage.MidnightVaultFacet.v1")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant FACET_STORAGE_LOCATION =
        0x2b96ad1a5ae2c37fba9e4676f69433c7b0859efbd15a70050a8d9be445e2eb00;

    function _getFacetStorage() internal pure returns (FacetStorage storage $) {
        assembly {
            $.slot := FACET_STORAGE_LOCATION
        }
    }

    /**********************************************************************************************/
    /*** Constants and Immutables                                                               ***/
    /**********************************************************************************************/

    bytes32 internal constant _LIMIT_BUY      = keccak256("LIMIT_MIDNIGHT_VAULT_BUY");
    bytes32 internal constant _LIMIT_SELL     = keccak256("LIMIT_MIDNIGHT_VAULT_SELL");
    bytes32 internal constant _LIMIT_WITHDRAW = keccak256("LIMIT_MIDNIGHT_VAULT_WITHDRAW");

    uint256 internal constant _WAD = 1e18;

    // Basis points a year to a WAD-scaled rate per second.
    uint256 internal constant _BPS_YEAR = 10_000 * 365 days;

    /// @inheritdoc IMidnightVaultFacet
    address public immutable override midnight;

    /// @inheritdoc IMidnightVaultFacet
    address public immutable override adapterFactory;

    /// @inheritdoc IMidnightVaultFacet
    address public immutable override vaultFactory;

    /// @inheritdoc IFacet
    string public constant override VERSION = "0.1.0-spike";

    constructor(address midnight_, address adapterFactory_, address vaultFactory_) {
        require(midnight_       != address(0), "MidnightVaultFacet/zero-midnight");
        require(adapterFactory_ != address(0), "MidnightVaultFacet/zero-adapter-factory");
        require(vaultFactory_   != address(0), "MidnightVaultFacet/zero-vault-factory");

        midnight       = midnight_;
        adapterFactory = adapterFactory_;
        vaultFactory   = vaultFactory_;
    }

    /**********************************************************************************************/
    /*** Admin Functions                                                                        ***/
    /**********************************************************************************************/

    /// @inheritdoc IMidnightVaultFacet
    function setMarketConfig(address adapter, Market calldata market, MarketConfig calldata config)
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        ( , address asset ) = _validateAdapter(adapter);

        bytes32 marketId = _validateMarket(market, asset);

        // Midnight: a market has been created (touched) iff its tick spacing is non-zero.
        require(IMidnight(midnight).tickSpacing(marketId) != 0, "MidnightVaultFacet/market-not-created");

        require(config.maxBuyTick <= MAX_TICK, "MidnightVaultFacet/max-buy-tick-oob");

        require(
            config.minSellTick <= MAX_TICK && TickLib.tickToPrice(config.minSellTick) != 0,
            "MidnightVaultFacet/min-sell-tick-oob"
        );

        require(config.maxSellYield != 0, "MidnightVaultFacet/max-sell-yield-not-set");

        _getFacetStorage().marketConfigs[adapter][marketId] = config;

        emit MidnightVaultMarketConfigSet(adapter, marketId, config);
    }

    /// @inheritdoc IMidnightVaultFacet
    function setSubRatifier(address adapter, address subRatifier, bool enabled)
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        _validateAdapter(adapter);

        require(subRatifier != address(0), "MidnightVaultFacet/zero-sub-ratifier");

        _getFacetStorage().subRatifiers[adapter][subRatifier] = enabled;

        _doCall(adapter, abi.encodeCall(IMidnightAdapterLike.setIsSubRatifier, (subRatifier, enabled)));

        emit MidnightVaultSubRatifierSet(adapter, subRatifier, enabled);
    }

    /// @inheritdoc IMidnightVaultFacet
    function setMaxRate(address adapter, uint256 maxRate)
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        ( address vault, ) = _validateAdapter(adapter);

        _doCall(vault, abi.encodeCall(IVaultV2Like.setMaxRate, (maxRate)));

        emit MidnightVaultMaxRateSet(adapter, maxRate);
    }

    /**********************************************************************************************/
    /*** Allocator Functions                                                                    ***/
    /**********************************************************************************************/

    /// @inheritdoc IMidnightVaultFacet
    function take(
        address          adapter,
        Offer   calldata offer,
        bytes   calldata ratifierData,
        uint256          units,
        uint256          assetsBound
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
        returns (uint256 assets)
    {
        bytes32 marketId = _validateTake(adapter, offer, units, assetsBound);

        // The adapter buys when it takes a sell offer, funded from the vault's idle assets only;
        // it sells when it takes a buy offer, and its onSell refuses any callback data.
        bool buying = !offer.buy;

        assets = _executeTake(
            adapter,
            marketId,
            buying,
            _encodeTake(offer, ratifierData, units, buying ? _idleFunding() : new bytes(0))
        );

        if (buying) {
            require(assets <= assetsBound, "MidnightVaultFacet/max-assets-in-exceeded");

            _decreaseRateLimit(getBuyRateLimitKey(adapter, marketId), assets);
        } else {
            require(assets >= assetsBound, "MidnightVaultFacet/min-assets-out-not-met");

            _decreaseRateLimit(getSellRateLimitKey(adapter, marketId), assets);
        }

        emit MidnightVaultTake(adapter, marketId, buying, units, assets);
    }

    /// @inheritdoc IMidnightVaultFacet
    function withdrawToVault(address adapter, Market calldata market, uint256 assets)
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        ( address vault, address asset ) = _validateAdapter(adapter);

        bytes32 marketId = _validateMarket(market, asset);

        _getOnboardedConfig(adapter, marketId);

        require(assets != 0, "MidnightVaultFacet/zero-assets");

        uint256 idleBefore = IERC20Like(asset).balanceOf(vault);

        _doCall(vault, abi.encodeCall(IVaultV2Like.deallocate, (adapter, abi.encode(market), assets)));

        require(
            IERC20Like(asset).balanceOf(vault) - idleBefore == assets,
            "MidnightVaultFacet/idle-delta-mismatch"
        );

        _decreaseRateLimit(getWithdrawRateLimitKey(adapter, marketId), assets);

        emit MidnightVaultWithdrawToVault(adapter, marketId, assets);
    }

    /// @inheritdoc IMidnightVaultFacet
    function ratifyOffer(
        address        adapter,
        address        subRatifier,
        Offer calldata offer,
        address        allowedTaker
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
        returns (bytes32 root)
    {
        ( , address asset ) = _validateAdapter(adapter);

        FacetStorage storage $ = _getFacetStorage();

        require($.subRatifiers[adapter][subRatifier], "MidnightVaultFacet/sub-ratifier-not-enabled");

        bytes32 marketId = _validateMarket(offer.market, asset);

        MarketConfig memory config = _getOnboardedConfig(adapter, marketId);

        require(config.maxOfferDuration != 0, "MidnightVaultFacet/make-not-enabled");

        _validateMakerOfferShape(adapter, offer);

        uint256 size = _validateMakerOfferWindowAndSize(offer, config);

        require($.offers[adapter][offer.group].size == 0, "MidnightVaultFacet/group-used");

        require(
            IMidnight(midnight).consumed(adapter, offer.group) == 0,
            "MidnightVaultFacet/group-consumed"
        );

        _validateMakerOfferPrice(marketId, offer, config);

        // The whole size is debited up front: no fill can move more loan token than it.
        _decreaseRateLimit(
            offer.buy ? getBuyRateLimitKey(adapter, marketId) : getSellRateLimitKey(adapter, marketId),
            size
        );

        // A one-offer tree: the root is the leaf and the proof is empty.
        root = MidnightOfferHashLib.hashPriceRatifierV1Offer(offer, allowedTaker);

        _doCall(
            subRatifier,
            abi.encodeCall(
                ISubRatifierLike.setIsRootRatified,
                (adapter, root, true, _getSharedControllerStorage().proxy)
            )
        );

        $.offers[adapter][offer.group] = MakerOffer({
            marketId    : marketId,
            subRatifier : subRatifier,
            root        : root,
            size        : uint128(size),
            buy         : offer.buy,
            active      : true
        });

        emit MidnightVaultOfferRatified(
            adapter, marketId, offer.group, subRatifier, root, offer.buy, size
        );
    }

    /// @inheritdoc IMidnightVaultFacet
    function cancelOffer(address adapter, bytes32 group)
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
        returns (uint256 refund)
    {
        MakerOffer storage record = _getFacetStorage().offers[adapter][group];

        require(record.active, "MidnightVaultFacet/offer-not-active");

        record.active = false;

        uint256 consumed = IMidnight(midnight).consumed(adapter, group);

        // Retire the group: Midnight never lets consumed decrease, so this cannot be undone.
        _doCall(adapter, abi.encodeCall(IMidnightAdapterLike.setConsumed, (group, type(uint128).max)));

        _doCall(
            record.subRatifier,
            abi.encodeCall(
                ISubRatifierLike.setIsRootRatified,
                (adapter, record.root, false, _getSharedControllerStorage().proxy)
            )
        );

        refund = consumed >= record.size ? 0 : record.size - consumed;

        if (refund != 0) {
            // Offboarded keys (maxAmount zeroed) are not revived.
            _tryIncreaseRateLimit(
                record.buy
                    ? getBuyRateLimitKey(adapter, record.marketId)
                    : getSellRateLimitKey(adapter, record.marketId),
                refund
            );
        }

        emit MidnightVaultOfferCancelled(adapter, group, consumed, refund);
    }

    /**********************************************************************************************/
    /*** View Functions                                                                         ***/
    /**********************************************************************************************/

    /// @inheritdoc IMidnightVaultFacet
    function getMarketConfig(address adapter, bytes32 marketId)
        external
        view
        override
        returns (MarketConfig memory)
    {
        return _getFacetStorage().marketConfigs[adapter][marketId];
    }

    /// @inheritdoc IMidnightVaultFacet
    function isSubRatifierEnabled(address adapter, address subRatifier)
        external
        view
        override
        returns (bool)
    {
        return _getFacetStorage().subRatifiers[adapter][subRatifier];
    }

    /// @inheritdoc IMidnightVaultFacet
    function getOffer(address adapter, bytes32 group)
        external
        view
        override
        returns (MakerOffer memory)
    {
        return _getFacetStorage().offers[adapter][group];
    }

    /// @inheritdoc IMidnightVaultFacet
    function getBuyRateLimitKey(address adapter, bytes32 marketId)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_BUY, adapter, marketId);
    }

    /// @inheritdoc IMidnightVaultFacet
    function getSellRateLimitKey(address adapter, bytes32 marketId)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_SELL, adapter, marketId);
    }

    /// @inheritdoc IMidnightVaultFacet
    function getWithdrawRateLimitKey(address adapter, bytes32 marketId)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_WITHDRAW, adapter, marketId);
    }

    /// @inheritdoc IMidnightVaultFacet
    function buyPriceCeiling(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        override
        returns (uint256)
    {
        return _buyPriceCeiling(_getFacetStorage().marketConfigs[adapter][marketId], ttm);
    }

    /// @inheritdoc IMidnightVaultFacet
    function sellPriceFloor(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        override
        returns (uint256)
    {
        return _sellPriceFloor(_getFacetStorage().marketConfigs[adapter][marketId], ttm);
    }

    /**********************************************************************************************/
    /*** Internal Functions                                                                     ***/
    /**********************************************************************************************/

    function _doCall(address target, bytes memory data) internal returns (bytes memory) {
        return IALMProxy(_getSharedControllerStorage().proxy).doCall(target, data);
    }

    /// @dev The adapter must be one the trusted factory deployed (so its code is the audited one),
    ///      against this facet's Midnight singleton, and its vault one the trusted factory deployed.
    function _validateAdapter(address adapter) internal view returns (address vault, address asset) {
        require(
            IMidnightAdapterFactoryLike(adapterFactory).isCreated(adapter),
            "MidnightVaultFacet/adapter-not-trusted"
        );

        require(
            IMidnightAdapterLike(adapter).midnight() == midnight,
            "MidnightVaultFacet/invalid-adapter-midnight"
        );

        vault = IMidnightAdapterLike(adapter).parentVault();

        require(IVaultV2FactoryLike(vaultFactory).isVaultV2(vault), "MidnightVaultFacet/vault-not-trusted");

        asset = IMidnightAdapterLike(adapter).asset();
    }

    function _validateMarket(Market calldata market, address asset)
        internal
        view
        returns (bytes32 marketId)
    {
        require(market.midnight  == midnight, "MidnightVaultFacet/invalid-midnight");
        require(market.loanToken == asset,    "MidnightVaultFacet/asset-mismatch");

        marketId = IdLib.toId(market);
    }

    function _getOnboardedConfig(address adapter, bytes32 marketId)
        internal
        view
        returns (MarketConfig memory config)
    {
        config = _getFacetStorage().marketConfigs[adapter][marketId];

        require(config.minSellTick != 0, "MidnightVaultFacet/market-not-onboarded");
    }

    /// @dev Checks a taker leg before any call and returns its market id. The settlement fee falls
    ///      on the taker, so it is added to a buy's price and taken off a sell's.
    function _validateTake(
        address          adapter,
        Offer   calldata offer,
        uint256          units,
        uint256          assetsBound
    )
        internal
        view
        returns (bytes32 marketId)
    {
        ( , address asset ) = _validateAdapter(adapter);

        marketId = _validateMarket(offer.market, asset);

        require(units != 0,             "MidnightVaultFacet/zero-units");
        require(offer.maker != adapter, "MidnightVaultFacet/self-take");

        MarketConfig memory config = _getOnboardedConfig(adapter, marketId);

        uint256 ttm   = _ttm(offer.market.maturity, block.timestamp);
        uint256 price = TickLib.tickToPrice(offer.tick);
        uint256 fee   = IMidnight(midnight).settlementFee(marketId, ttm);

        if (!offer.buy) {
            require(config.maxBuyTick != 0, "MidnightVaultFacet/buy-not-enabled");

            _validateBuyMarketState(marketId, config);

            require(price + fee <= _buyPriceCeiling(config, ttm), "MidnightVaultFacet/buy-price-too-high");
        } else {
            require(assetsBound != 0, "MidnightVaultFacet/min-assets-out-not-set");

            require(price >= _sellPriceFloor(config, ttm) + fee, "MidnightVaultFacet/sell-price-too-low");
        }
    }

    function _encodeTake(
        Offer   calldata offer,
        bytes   calldata ratifierData,
        uint256          units,
        bytes   memory   takerCallbackData
    )
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(IMidnightAdapterLike.take, (offer, ratifierData, units, takerCallbackData));
    }

    /// @dev Runs the adapter take and returns the assets the vault paid (buy) or received (sell),
    ///      which must equal the change in the vault's idle balance. The adapter must end debt free.
    function _executeTake(address adapter, bytes32 marketId, bool buying, bytes memory callData)
        internal
        returns (uint256 assets)
    {
        address vault = IMidnightAdapterLike(adapter).parentVault();
        address asset = IMidnightAdapterLike(adapter).asset();

        uint256 idleBefore = IERC20Like(asset).balanceOf(vault);

        ( uint256 buyerAssets, uint256 sellerAssets ) =
            abi.decode(_doCall(adapter, callData), (uint256, uint256));

        uint256 idleAfter = IERC20Like(asset).balanceOf(vault);

        require(IMidnight(midnight).debt(marketId, adapter) == 0, "MidnightVaultFacet/debt-not-zero");

        if (buying) {
            require(idleBefore >= idleAfter && idleBefore - idleAfter == buyerAssets, "MidnightVaultFacet/idle-delta-mismatch");

            assets = buyerAssets;
        } else {
            require(idleAfter >= idleBefore && idleAfter - idleBefore == sellerAssets, "MidnightVaultFacet/idle-delta-mismatch");

            assets = sellerAssets;
        }
    }

    function _validateBuyMarketState(bytes32 marketId, MarketConfig memory config) internal view {
        require(
            IMidnight(midnight).continuousFee(marketId) <= config.maxContinuousFee,
            "MidnightVaultFacet/continuous-fee-too-high"
        );

        require(
            IMidnight(midnight).lossFactor(marketId) <= config.maxLossFactor,
            "MidnightVaultFacet/loss-factor-too-high"
        );
    }

    /// @dev Fields a resting adapter offer must have for the adapter to accept its fills and for the
    ///      facet's one-offer-per-group accounting to hold.
    function _validateMakerOfferShape(address adapter, Offer calldata offer) internal pure {
        require(offer.maker    == adapter, "MidnightVaultFacet/invalid-maker");
        require(offer.ratifier == adapter, "MidnightVaultFacet/invalid-ratifier");
        require(offer.callback == adapter, "MidnightVaultFacet/invalid-callback");

        require(offer.reduceOnly == !offer.buy, "MidnightVaultFacet/invalid-reduce-only");

        if (offer.buy) {
            require(offer.receiverIfMakerIsSeller == address(0), "MidnightVaultFacet/invalid-receiver");

            require(
                keccak256(offer.callbackData) == keccak256(_idleFunding()),
                "MidnightVaultFacet/invalid-callback-data"
            );
        } else {
            require(offer.receiverIfMakerIsSeller == adapter, "MidnightVaultFacet/invalid-receiver");
            require(offer.callbackData.length == 0,           "MidnightVaultFacet/invalid-callback-data");
        }
    }

    function _validateMakerOfferWindowAndSize(Offer calldata offer, MarketConfig memory config)
        internal
        view
        returns (uint256 size)
    {
        // Exactly one of the two caps is set, below the value a group cancel writes.
        require(
            (offer.maxUnits == 0) != (offer.maxAssets == 0),
            "MidnightVaultFacet/invalid-offer-size"
        );

        size = uint256(offer.maxUnits) + uint256(offer.maxAssets);

        require(size < type(uint128).max, "MidnightVaultFacet/offer-size-oob");

        uint256 from = _max(offer.start, block.timestamp);

        require(offer.expiry > from, "MidnightVaultFacet/offer-expired");

        require(
            offer.expiry - from <= config.maxOfferDuration,
            "MidnightVaultFacet/offer-window-too-long"
        );
    }

    /// @dev The maker pays no settlement fee, so the offer's tick price is what the adapter pays or
    ///      receives. A fixed price earns more the shorter the term, so a buy is priced at its
    ///      earliest possible fill and a sell at its latest: the worst case of each over the window.
    function _validateMakerOfferPrice(bytes32 marketId, Offer calldata offer, MarketConfig memory config)
        internal
        view
    {
        uint256 price = TickLib.tickToPrice(offer.tick);

        if (offer.buy) {
            require(config.maxBuyTick != 0, "MidnightVaultFacet/buy-not-enabled");

            _validateBuyMarketState(marketId, config);

            require(
                offer.continuousFeeCap <= config.maxContinuousFee,
                "MidnightVaultFacet/continuous-fee-cap-too-high"
            );

            uint256 ttm = _ttm(offer.market.maturity, _max(offer.start, block.timestamp));

            require(price <= _buyPriceCeiling(config, ttm), "MidnightVaultFacet/buy-price-too-high");
        } else {
            uint256 ttm = _ttm(offer.market.maturity, offer.expiry);

            require(price >= _sellPriceFloor(config, ttm), "MidnightVaultFacet/sell-price-too-low");
        }
    }

    /// @dev min(tick ceiling, the price that earns exactly `minBuyYield` simple over `ttm`).
    function _buyPriceCeiling(MarketConfig memory config, uint256 ttm) internal pure returns (uint256) {
        uint256 tickCeiling  = TickLib.tickToPrice(config.maxBuyTick);
        uint256 yieldCeiling = _WAD * _WAD / (_WAD + _rate(config.minBuyYield) * ttm);

        return tickCeiling < yieldCeiling ? tickCeiling : yieldCeiling;
    }

    /// @dev max(tick floor, the price that gives up exactly `maxSellYield` simple over `ttm`).
    function _sellPriceFloor(MarketConfig memory config, uint256 ttm) internal pure returns (uint256) {
        uint256 tickFloor  = TickLib.tickToPrice(config.minSellTick);
        uint256 denom      = _WAD + _rate(config.maxSellYield) * ttm;
        uint256 yieldFloor = (_WAD * _WAD + denom - 1) / denom;

        return tickFloor > yieldFloor ? tickFloor : yieldFloor;
    }

    function _rate(uint16 bps) internal pure returns (uint256) {
        return uint256(bps) * _WAD / _BPS_YEAR;
    }

    function _ttm(uint256 maturity, uint256 at) internal pure returns (uint256) {
        return maturity > at ? maturity - at : 0;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    /// @dev The adapter's buy callback data selecting the vault's idle assets as funding source and
    ///      no bound contract.
    function _idleFunding() internal pure returns (bytes memory) {
        return abi.encode(address(0), bytes(""), address(0));
    }

}
