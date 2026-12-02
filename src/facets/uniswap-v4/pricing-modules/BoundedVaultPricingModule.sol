// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { FullMath } from "../../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/FullMath.sol";

import { VaultPricingModule } from "./VaultPricingModule.sol";

/**
 * @title  BoundedVaultPricingModule
 * @notice A `VaultPricingModule` that bounds the exchange rate of the vault, so that a manipulated
 *         `convertToAssets` can only move the price within a narrow, time-dependent range:
 *         - The rate can never move below the last checkpointed (reference) rate, as that would
 *           allow the price to be walked down step by step.
 *         - The rate can not exceed the reference rate plus `maxGrowthPerYear` (relative, 1e18 =
 *           100%) linearly accrued over the time since the reference was recorded.
 *         Whenever the rate moves up, the reference is re-anchored to it (and the growth allowance
 *         resets), so the allowed range is bounded by the time since the module was last used. As
 *         the allowance compounds on top of every re-anchored reference, cumulative growth is
 *         bounded by `exp(maxGrowthPerYear)` per year, no matter how often the reference moves.
 *         The rate is not re-anchored while it does not change, so that vaults that accrue yield in
 *         steps keep accumulating their growth allowance.
 *         Bounds apply to the exchange rate only. The price of the underlying asset is validated
 *         by its own module.
 *         `currentPrice` reverts if the rate is out of bounds, in which case the admin can accept
 *         it by calling `resetCheckpoint`.
 */
contract BoundedVaultPricingModule is VaultPricingModule {

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when the max growth of the exchange rate per year is set.
     * @param  maxGrowthPerYear Max relative growth per year (1e18 = 100%).
     */
    event MaxGrowthPerYearSet(uint256 maxGrowthPerYear);

    /**
     * @notice Emitted when the reference exchange rate is re-anchored by the admin.
     * @param  rate Exchange rate, i.e. assets (base units) for `SAMPLE_SHARES` base units of shares.
     */
    event CheckpointReset(uint256 rate);

    /**********************************************************************************************/
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @notice Timestamp at which the reference rate (`lastRate`) was recorded.
    uint256 public refTimestamp;

    /// @notice Max relative growth of the exchange rate per year (1e18 = 100%).
    uint256 public maxGrowthPerYear;

    /**********************************************************************************************/
    /*** Constructor                                                                            ***/
    /**********************************************************************************************/

    /**
     * @param owner_            Admin of the module.
     * @param scale_            Precision of the price, which must match that of `assetModule_`.
     * @param vault_            The ERC4626 vault whose shares are priced.
     * @param assetModule_      Pricing module of the underlying asset of the vault.
     * @param maxGrowthPerYear_ Max relative growth of the exchange rate per year (1e18 = 100%).
     */
    constructor(
        address owner_,
        uint256 scale_,
        address vault_,
        address assetModule_,
        uint256 maxGrowthPerYear_
    )
        VaultPricingModule(owner_, scale_, vault_, assetModule_)
    {
        _setMaxGrowthPerYear(maxGrowthPerYear_);

        refTimestamp = block.timestamp;
    }

    /**********************************************************************************************/
    /*** External Admin Functions                                                               ***/
    /**********************************************************************************************/

    /**
     * @notice Sets the max growth of the exchange rate per year, and re-anchors the reference to
     *         the current rate (which also requires the vault to be queryable).
     * @param  maxGrowthPerYear_ Max relative growth per year (1e18 = 100%).
     */
    function setMaxGrowthPerYear(uint256 maxGrowthPerYear_) external onlyOwner {
        _setMaxGrowthPerYear(maxGrowthPerYear_);
        _resetCheckpoint();
    }

    /**
     * @notice Re-anchors the reference to the current exchange rate, whether it is above or below
     *         the previous reference, and resets the growth allowance. Used to accept a
     *         legitimate drop or jump of the exchange rate.
     */
    function resetCheckpoint() external onlyOwner {
        _resetCheckpoint();
    }

    /**********************************************************************************************/
    /*** External View Functions                                                                ***/
    /**********************************************************************************************/

    /**
     * @notice Returns the range of exchange rates that is currently accepted by `currentPrice`.
     * @return minRate Min accepted rate (the reference rate).
     * @return maxRate Max accepted rate.
     */
    function getRateLimits() external view returns (uint256 minRate, uint256 maxRate) {
        return (lastRate, _getMaxRate());
    }

    /**********************************************************************************************/
    /*** Internal Functions                                                                     ***/
    /**********************************************************************************************/

    function _validateRate(uint256 rate) internal override {
        require(
            rate >= lastRate && rate <= _getMaxRate(),
            "BoundedVaultPricingModule/rate-out-of-bounds"
        );

        // NOTE: The timestamp is not moved when the rate did not change, so that vaults that
        //       accrue yield in steps keep accumulating their growth allowance.
        if (rate != lastRate) {
            refTimestamp = block.timestamp;
        }
    }

    function _setMaxGrowthPerYear(uint256 maxGrowthPerYear_) internal {
        require(
            maxGrowthPerYear_ > 0 && maxGrowthPerYear_ <= 1e18,
            "BoundedVaultPricingModule/invalid-max-growth"
        );

        emit MaxGrowthPerYearSet(maxGrowthPerYear = maxGrowthPerYear_);
    }

    function _resetCheckpoint() internal {
        uint256 rate = _getRate();

        require(rate != 0, "BoundedVaultPricingModule/zero-rate");

        lastRate     = rate;
        refTimestamp = block.timestamp;

        emit CheckpointReset(rate);
    }

    function _getMaxRate() internal view returns (uint256) {
        // NOTE: `maxGrowthPerYear <= 1e18` and the elapsed time is bounded, so the product of
        //       them can not overflow.
        return lastRate + FullMath.mulDiv(
            lastRate,
            maxGrowthPerYear * (block.timestamp - refTimestamp),
            1e18 * 365 days
        );
    }

}
