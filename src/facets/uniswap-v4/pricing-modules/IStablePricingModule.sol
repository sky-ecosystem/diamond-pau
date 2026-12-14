// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IPricingModule } from "./IPricingModule.sol";

/**
 * @title  IStablePricingModule
 * @notice Pricing module that prices a token at par, i.e. one whole token (10**tokenDecimals
 *         base units) is worth exactly 1.0 of the denomination (`scale`), so one base unit is
 *         worth `scale / 10**tokenDecimals`. For example, with a `scale` of 1e18, 1 USDC base
 *         unit is priced at 1e12, and 1 USDS base unit is priced at 1.
 */
interface IStablePricingModule is IPricingModule {

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Price of one base unit of the token, with precision `scale`.
    function price() external view returns (uint256);

}
