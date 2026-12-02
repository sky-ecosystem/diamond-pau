// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IPricingModule } from "./IPricingModule.sol";

/**
 * @title  PricingModule
 * @notice Base of all pricing modules: immutable `scale` and a simple admin (`owner`) with 1-step
 *         ownership transfer.
 */
abstract contract PricingModule is IPricingModule {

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
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IPricingModule
    uint256 public immutable override scale;

    /// @notice Admin of the module, which can change its parameters and transfer ownership.
    address public owner;

    /**********************************************************************************************/
    /*** Modifiers                                                                              ***/
    /**********************************************************************************************/

    modifier onlyOwner() {
        require(msg.sender == owner, "PricingModule/not-owner");
        _;
    }

    /**********************************************************************************************/
    /*** Constructor                                                                            ***/
    /**********************************************************************************************/

    constructor(address owner_, uint256 scale_) {
        require(owner_ != address(0), "PricingModule/zero-owner");
        require(scale_ != 0,          "PricingModule/zero-scale");

        scale = scale_;

        emit OwnershipTransferred(address(0), owner = owner_);
    }

    /**********************************************************************************************/
    /*** External Admin Functions                                                               ***/
    /**********************************************************************************************/

    /**
     * @notice Transfers the ownership of the module to `newOwner`, effective immediately.
     * @param  newOwner Address of the new owner.
     */
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "PricingModule/zero-owner");

        emit OwnershipTransferred(owner, newOwner);

        owner = newOwner;
    }

}
