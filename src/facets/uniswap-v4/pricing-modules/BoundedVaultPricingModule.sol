// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { FullMath } from "../../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/FullMath.sol";

import { IBoundedVaultPricingModule } from "./IBoundedVaultPricingModule.sol";
import { VaultPricingModule }         from "./VaultPricingModule.sol";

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
contract BoundedVaultPricingModule is IBoundedVaultPricingModule, VaultPricingModule {

    /**********************************************************************************************/
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IBoundedVaultPricingModule
    uint256 public override refTimestamp;

    /// @inheritdoc IBoundedVaultPricingModule
    uint256 public override maxGrowthPerYear;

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

    /// @inheritdoc IBoundedVaultPricingModule
    function setMaxGrowthPerYear(uint256 maxGrowthPerYear_) external override onlyOwner {
        _setMaxGrowthPerYear(maxGrowthPerYear_);
        _resetCheckpoint();
    }

    /// @inheritdoc IBoundedVaultPricingModule
    function resetCheckpoint() external override onlyOwner {
        _resetCheckpoint();
    }

    /**********************************************************************************************/
    /*** External View Functions                                                                ***/
    /**********************************************************************************************/

    /// @inheritdoc IBoundedVaultPricingModule
    function getRateLimits() external view override returns (uint256 minRate, uint256 maxRate) {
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
