// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Market, Offer } from "../../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";

import { IFacet } from "../IFacet.sol";

/**
 * @title  IMidnightVaultFacet
 * @notice PAU facet that drives a Morpho Vault V2 `MidnightAdapter` on behalf of the ALMProxy, which
 *         is the vault's only external allocator. The ALMProxy holds vault shares (entered and exited
 *         through `ERC4626Facet`); this facet is the complete list of what the Planner can make the
 *         proxy do as an allocator of that vault, adapter and its sub-ratifiers. Every value-moving
 *         call is rate limited per `(adapter, marketId)` and price bounded per market; every setter
 *         is admin only. See `specs/midnight-vault.md`.
 */
interface IMidnightVaultFacet is IFacet {

    /**********************************************************************************************/
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    /**
     * @notice Per `(adapter, marketId)` configuration. All zero means not onboarded.
     * @param  maxBuyTick       Ceiling tick on the all-in price of a buy. `0` disables buying.
     * @param  minSellTick      Floor tick on the net price of a sell. Non-zero marks the market as
     *                          onboarded.
     * @param  minBuyYield      Lowest simple yield a buy may lock in, in basis points a year.
     * @param  maxSellYield     Highest simple yield a sell may give up, in basis points a year.
     *                          Must be non-zero.
     * @param  maxContinuousFee Highest Midnight continuous fee (per second, WAD) a buy tolerates;
     *                          also the ceiling on a maker buy offer's `continuousFeeCap`.
     * @param  maxOfferDuration Longest window, in seconds, a maker offer may stay takeable. `0`
     *                          disables maker offers on the market.
     * @param  maxLossFactor    Highest Midnight loss factor a buy tolerates.
     */
    struct MarketConfig {
        uint16  maxBuyTick;
        uint16  minSellTick;
        uint16  minBuyYield;
        uint16  maxSellYield;
        uint32  maxContinuousFee;
        uint32  maxOfferDuration;
        uint128 maxLossFactor;
    }

    /**
     * @notice A maker offer ratified through this facet, keyed by `(adapter, group)`.
     * @param  marketId    The offer's market.
     * @param  subRatifier The sub-ratifier the offer's root was ratified on.
     * @param  root        The ratified root (the offer's leaf hash: a one-offer tree).
     * @param  size        The offer's `maxUnits` or `maxAssets`, whichever is set; what was debited.
     * @param  buy         The offer's direction, from the adapter's point of view.
     * @param  active      Whether the offer is still ratified and not cancelled through the facet.
     */
    struct MakerOffer {
        bytes32 marketId;
        address subRatifier;
        bytes32 root;
        uint128 size;
        bool    buy;
        bool    active;
    }

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    event MidnightVaultMarketConfigSet(
        address indexed adapter,
        bytes32 indexed marketId,
        MarketConfig    config
    );

    event MidnightVaultSubRatifierSet(
        address indexed adapter,
        address indexed subRatifier,
        bool            enabled
    );

    event MidnightVaultMaxRateSet(address indexed adapter, uint256 maxRate);

    event MidnightVaultTake(
        address indexed adapter,
        bytes32 indexed marketId,
        bool            buy,
        uint256         units,
        uint256         assets
    );

    event MidnightVaultWithdrawToVault(
        address indexed adapter,
        bytes32 indexed marketId,
        uint256         assets
    );

    event MidnightVaultOfferRatified(
        address indexed adapter,
        bytes32 indexed marketId,
        bytes32 indexed group,
        address         subRatifier,
        bytes32         root,
        bool            buy,
        uint256         size
    );

    event MidnightVaultOfferCancelled(
        address indexed adapter,
        bytes32 indexed group,
        uint256         consumed,
        uint256         refund
    );

    /**********************************************************************************************/
    /*** Admin Functions                                                                        ***/
    /**********************************************************************************************/

    /**
     * @notice Onboards or reconfigures a market for an adapter. Requires the adapter to come from
     *         the trusted adapter factory, its vault from the trusted vault factory, the market to
     *         exist on the Midnight singleton and to lend the adapter's asset.
     */
    function setMarketConfig(address adapter, Market calldata market, MarketConfig calldata config)
        external;

    /**
     * @notice Enables or disables a sub-ratifier on the adapter (`adapter.setIsSubRatifier`) and in
     *         the facet's own allowlist, which `ratifyOffer` reads.
     */
    function setSubRatifier(address adapter, address subRatifier, bool enabled) external;

    /**
     * @notice Sets the vault's `maxRate`, the cap on how fast the share price may grow, which the
     *         vault reserves to its allocators.
     */
    function setMaxRate(address adapter, uint256 maxRate) external;

    /**********************************************************************************************/
    /*** Allocator Functions                                                                    ***/
    /**********************************************************************************************/

    /**
     * @notice Takes a third party's offer through the adapter. Taking a sell offer buys credit,
     *         funded from the vault's idle assets; taking a buy offer sells credit, with the
     *         proceeds landing in the vault's idle assets.
     * @param  adapter      The Midnight adapter.
     * @param  offer        The counterparty's offer.
     * @param  ratifierData The counterparty ratifier's data.
     * @param  units        Units to take.
     * @param  assetsBound  `maxAssetsIn` on a buy, `minAssetsOut` on a sell (must be non-zero).
     * @return assets       Assets paid by the vault on a buy, received by it on a sell.
     */
    function take(
        address          adapter,
        Offer   calldata offer,
        bytes   calldata ratifierData,
        uint256          units,
        uint256          assetsBound
    ) external returns (uint256 assets);

    /**
     * @notice Withdraws repaid assets from a market to the vault's idle assets
     *         (`vault.deallocate(adapter, abi.encode(market), assets)`).
     */
    function withdrawToVault(address adapter, Market calldata market, uint256 assets) external;

    /**
     * @notice Ratifies one adapter maker offer on a sub-ratifier as a one-leaf tree, after checking
     *         every field against the market config, and debits the offer's full size from the
     *         rate limit of its direction.
     * @param  allowedTaker Restricts the taker, or `address(0)` for anyone. Part of the leaf.
     * @return root         The ratified root; takers pass `abi.encode(subRatifier,
     *                      abi.encode(root, 0, new bytes32[](0), allowedTaker))` as ratifier data.
     */
    function ratifyOffer(
        address        adapter,
        address        subRatifier,
        Offer calldata offer,
        address        allowedTaker
    ) external returns (bytes32 root);

    /**
     * @notice Cancels an offer ratified through the facet: retires its group on Midnight, unratifies
     *         its root and returns the unfilled part of its size to the rate limit.
     * @return refund The amount credited back to the rate limit.
     */
    function cancelOffer(address adapter, bytes32 group) external returns (uint256 refund);

    /**********************************************************************************************/
    /*** View Functions                                                                         ***/
    /**********************************************************************************************/

    function midnight() external view returns (address);

    function adapterFactory() external view returns (address);

    function vaultFactory() external view returns (address);

    function getMarketConfig(address adapter, bytes32 marketId)
        external
        view
        returns (MarketConfig memory);

    function isSubRatifierEnabled(address adapter, address subRatifier)
        external
        view
        returns (bool);

    function getOffer(address adapter, bytes32 group) external view returns (MakerOffer memory);

    function getBuyRateLimitKey(address adapter, bytes32 marketId) external pure returns (bytes32);

    function getSellRateLimitKey(address adapter, bytes32 marketId) external pure returns (bytes32);

    function getWithdrawRateLimitKey(address adapter, bytes32 marketId)
        external
        pure
        returns (bytes32);

    /// @notice The ceiling on a buy's all-in price at `ttm` seconds to maturity.
    function buyPriceCeiling(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        returns (uint256);

    /// @notice The floor on a sell's net price at `ttm` seconds to maturity.
    function sellPriceFloor(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        returns (uint256);

}
