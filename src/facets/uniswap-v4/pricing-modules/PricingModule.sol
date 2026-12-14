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
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IPricingModule
    uint256 public immutable override scale;

    /// @inheritdoc IPricingModule
    address public override owner;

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

    /// @inheritdoc IPricingModule
    function transferOwnership(address newOwner) external override onlyOwner {
        require(newOwner != address(0), "PricingModule/zero-owner");

        emit OwnershipTransferred(owner, newOwner);

        owner = newOwner;
    }

}
