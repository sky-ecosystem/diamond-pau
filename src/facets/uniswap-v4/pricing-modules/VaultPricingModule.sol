// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { FullMath } from "../../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/FullMath.sol";

import { IPricingModule }      from "./IPricingModule.sol";
import { IVaultPricingModule } from "./IVaultPricingModule.sol";
import { PricingModule }       from "./PricingModule.sol";

interface IERC4626Like {

    function convertToAssets(uint256 shares) external view returns (uint256 assets);

}

/**
 * @title  VaultPricingModule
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
contract VaultPricingModule is IVaultPricingModule, PricingModule {

    /**********************************************************************************************/
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IVaultPricingModule
    uint256 public constant override SAMPLE_SHARES = 1e36;

    /// @inheritdoc IVaultPricingModule
    address public immutable override vault;

    /// @inheritdoc IVaultPricingModule
    address public immutable override assetPricingModule;

    /// @inheritdoc IVaultPricingModule
    uint256 public override lastRate;

    /**********************************************************************************************/
    /*** Constructor                                                                            ***/
    /**********************************************************************************************/

    /**
     * @param owner_              Admin of the module.
     * @param scale_              Precision of the price, which must match that of `assetPricingModule_`.
     * @param vault_              The ERC4626 vault whose shares are priced.
     * @param assetPricingModule_ Pricing module of the underlying asset of the vault.
     */
    constructor(address owner_, uint256 scale_, address vault_, address assetPricingModule_)
        PricingModule(owner_, scale_)
    {
        require(vault_              != address(0), "VaultPricingModule/zero-vault");
        require(assetPricingModule_ != address(0), "VaultPricingModule/zero-asset-pricing-module");

        require(
            IPricingModule(assetPricingModule_).scale() == scale_,
            "VaultPricingModule/scale-mismatch"
        );

        vault              = vault_;
        assetPricingModule = assetPricingModule_;

        // The initial checkpoint is the current rate.
        lastRate = _getRate();

        require(lastRate != 0, "VaultPricingModule/zero-rate");
    }

    /**********************************************************************************************/
    /*** External Functions                                                                     ***/
    /**********************************************************************************************/

    /// @inheritdoc IPricingModule
    function currentPrice() external override returns (uint256 price) {
        uint256 rate = _getRate();

        require(rate != 0, "VaultPricingModule/zero-rate");

        _validateRate(rate);

        if (rate != lastRate) {
            lastRate = rate;

            emit RateCheckpointed(rate);
        }

        price = _toPrice(rate, IPricingModule(assetPricingModule).currentPrice());

        require(price != 0, "VaultPricingModule/zero-price");
    }

    /// @inheritdoc IPricingModule
    function lastPrice() external view override returns (uint256) {
        return _toPrice(lastRate, IPricingModule(assetPricingModule).lastPrice());
    }

    /**********************************************************************************************/
    /*** Internal Functions                                                                     ***/
    /**********************************************************************************************/

    /// @dev Hook to validate (and possibly update the state for) the current exchange rate, before
    ///      it is checkpointed. Must revert if the rate is not acceptable.
    function _validateRate(uint256 rate) internal virtual { }

    function _getRate() internal view returns (uint256) {
        return IERC4626Like(vault).convertToAssets(SAMPLE_SHARES);
    }

    function _toPrice(uint256 rate, uint256 assetPrice) internal pure returns (uint256) {
        return FullMath.mulDiv(rate, assetPrice, SAMPLE_SHARES);
    }

}
