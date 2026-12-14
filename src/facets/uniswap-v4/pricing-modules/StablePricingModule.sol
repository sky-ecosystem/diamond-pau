// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IPricingModule }       from "./IPricingModule.sol";
import { IStablePricingModule } from "./IStablePricingModule.sol";
import { PricingModule }        from "./PricingModule.sol";

/**
 * @title  StablePricingModule
 * @notice Prices a token at par, i.e. one whole token (10**tokenDecimals base units) is worth
 *         exactly 1.0 of the denomination (`scale`), so one base unit is worth
 *         `scale / 10**tokenDecimals`. For example, with a `scale` of 1e18, 1 USDC base unit is
 *         priced at 1e12, and 1 USDS base unit is priced at 1.
 */
contract StablePricingModule is IStablePricingModule, PricingModule {

    /// @inheritdoc IStablePricingModule
    uint256 public immutable override price;

    /**
     * @param owner_         Admin of the module.
     * @param scale_         Precision of the price (value of 1.0 of the denomination).
     * @param tokenDecimals_ Decimals of the token. `scale_` must be a multiple of
     *                       `10**tokenDecimals_`, so that the price of a base unit is exact.
     */
    constructor(address owner_, uint256 scale_, uint8 tokenDecimals_) PricingModule(owner_, scale_) {
        require(tokenDecimals_ <= 77, "StablePricingModule/invalid-decimals");

        uint256 unit = 10 ** tokenDecimals_;

        require(scale_ % unit == 0, "StablePricingModule/invalid-scale");

        price = scale_ / unit;
    }

    /// @inheritdoc IPricingModule
    function currentPrice() external view override returns (uint256) {
        return price;
    }

    /// @inheritdoc IPricingModule
    function lastPrice() external view override returns (uint256) {
        return price;
    }

}
