// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IPricingModule } from "./IPricingModule.sol";

/**
 * @title  IVaultPricingModule
 * @notice Prices the shares of an ERC4626 vault as the exchange rate (`convertToAssets`) times the
 *         price of the vault's underlying asset, which is provided by another pricing module (e.g.
 *         a `StablePricingModule`, or another `VaultPricingModule` for nested vaults).
 *         The exchange rate is checkpointed every time `currentPrice` is called, so that
 *         `lastPrice` can be served without querying the vault.
 * @dev    The exchange rate is sampled from `SAMPLE_SHARES` base units of shares, as the assets of
 *         a single share only have the precision of the asset decimals, which makes the rate too
 *         coarse (and possibly zero) for vaults with fewer asset decimals than share decimals.
 *         This contract applies no bounds on the rate, see `BoundedVaultPricingModule`.
 */
interface IVaultPricingModule is IPricingModule {

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when the checkpointed exchange rate changes.
     * @param  rate Exchange rate, i.e. assets (base units) for `SAMPLE_SHARES` base units of shares.
     */
    event RateCheckpointed(uint256 rate);

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Amount of shares (base units) at which the exchange rate is sampled.
    function SAMPLE_SHARES() external pure returns (uint256);

    /// @notice The ERC4626 vault whose shares are priced.
    function vault() external view returns (address);

    /// @notice Pricing module of the underlying asset of the vault.
    function assetPricingModule() external view returns (address);

    /// @notice Last checkpointed exchange rate: assets (base units) for `SAMPLE_SHARES` of shares.
    function lastRate() external view returns (uint256);

}
