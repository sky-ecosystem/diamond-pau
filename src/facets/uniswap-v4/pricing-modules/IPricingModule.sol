// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

/**
 * @title  IPricingModule
 * @notice Oracle-like module that prices a single token, for use by the `UniswapV4Facet`.
 * @dev    Prices are for ONE BASE UNIT of the token (e.g. 1 wei, not 1 whole token), in an
 *         arbitrary denomination (e.g. USD) with precision `scale()`. This way the token decimals
 *         are folded into the price, and the value of `amount` base units is `amount * price`
 *         (with precision `scale()`).
 *         All modules whose tokens are paired in a pool must share the same denomination and
 *         `scale()`.
 */
interface IPricingModule {

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when the ownership of the module is transferred.
     * @param  previousOwner Address of the previous owner.
     * @param  newOwner      Address of the new owner.
     */
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    /**********************************************************************************************/
    /*** Interactive Functions                                                                  ***/
    /**********************************************************************************************/

    /**
     * @notice Returns the current price of one base unit of the token, and checkpoints it (and
     *         validates it, for modules that have bounds). Can revert if the price is invalid.
     * @return price Price of one base unit of the token, with precision `scale()`. Never zero.
     */
    function currentPrice() external returns (uint256 price);

    /**
     * @notice Transfers the ownership of the module to `newOwner`, effective immediately.
     * @param  newOwner Address of the new owner.
     */
    function transferOwnership(address newOwner) external;

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Admin of the module, which can change its parameters and transfer ownership.
    function owner() external view returns (address);

    /**
     * @notice Returns the precision of the prices, i.e. the value of 1.0 of the denomination.
     */
    function scale() external view returns (uint256 scale);

    /**********************************************************************************************/
    /*** View/Pure Functions                                                                    ***/
    /**********************************************************************************************/

    /**
     * @notice Returns the price of one base unit of the token as of the last checkpoint, without
     *         querying or validating anything that can revert due to the token's current state.
     * @return price Price of one base unit of the token, with precision `scale()`.
     */
    function lastPrice() external view returns (uint256 price);

}
