// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { ApproveLib } from "../../libraries/ApproveLib.sol";

import {
    makeAddressAddressAddressAddressKey,
    makeAddressAddressAddressKey
} from "../../libraries/RateLimitHelpers.sol";

import { IALMProxy } from "../../interfaces/IALMProxy.sol";

import { IFacet } from "../IFacet.sol";

import { Facet } from "../Facet.sol";

import { ISwapAssetFacet } from "./ISwapAssetFacet.sol";

interface ICounterpartyProxyLike {

    function CONTROLLER() external view returns (bytes32);

    function hasRole(bytes32 role, address account) external view returns (bool);

}

interface ICounterpartyControllerLike {

    function swapAsset_completeSwap(address assetOut, address assetIn, uint256 amountOut) external;

    function proxy() external view returns (address);

}

interface IERC20Like {

    function transferFrom(address from, address to, uint256 amount) external returns (bool success);

    function allowance(address owner, address spender) external view returns (uint256 amount);

    function balanceOf(address owner) external view returns (uint256 balance);

    function decimals() external view returns (uint8 decimals);

}

contract SwapAssetFacet is ISwapAssetFacet, Facet {

    /**********************************************************************************************/
    /*** Constants                                                                              ***/
    /**********************************************************************************************/

    bytes32 internal constant _LIMIT_SWAP_INITIATE = keccak256("LIMIT_SWAP_ASSET_INITIATE");
    bytes32 internal constant _LIMIT_SWAP_COMPLETE = keccak256("LIMIT_SWAP_ASSET_COMPLETE");

    // Not compatible with 1.0.0: a swap between 1.0.0 and 1.1.0 reverts.
    /// @inheritdoc IFacet
    string public constant override VERSION = "1.1.0";

    /**********************************************************************************************/
    /*** External Interactive Allocator Functions                                               ***/
    /**********************************************************************************************/

    /// @inheritdoc ISwapAssetFacet
    function initiateSwap(
        address counterpartyController,
        address assetOut,
        address assetIn,
        uint256 amountOut
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        require(assetOut != assetIn, "SwapAssetFacet/same-asset");

        address counterpartyProxy = ICounterpartyControllerLike(counterpartyController).proxy();

        require(
            ICounterpartyProxyLike(counterpartyProxy).hasRole(
                ICounterpartyProxyLike(counterpartyProxy).CONTROLLER(),
                counterpartyController
            ),
            "SwapAssetFacet/invalid-counterparty-controller"
        );

        _decreaseRateLimit(
            getInitiateSwapRateLimitKey(
                assetOut,
                counterpartyProxy,
                counterpartyController,
                assetIn
            ),
            amountOut
        );

        uint256 amountIn = _convertAmount(assetOut, assetIn, amountOut);

        _tryIncreaseRateLimit(
            getInitiateSwapRateLimitKey(
                assetIn,
                counterpartyProxy,
                counterpartyController,
                assetOut
            ),
            amountIn
        );

        address proxy = _getSharedControllerStorage().proxy;

        // Adds to the existing allowance, so an unclaimed approval from an earlier swap is kept.
        uint256 existingAllowance = IERC20Like(assetOut).allowance(proxy, counterpartyProxy);

        ApproveLib.approve(assetOut, proxy, counterpartyProxy, existingAllowance + amountOut);

        uint256 startingAssetsOutBalance = IERC20Like(assetOut).balanceOf(counterpartyProxy);
        uint256 startingAllowanceIn      = IERC20Like(assetIn).allowance(counterpartyProxy, proxy);

        IALMProxy(proxy).doCall(
            counterpartyController,
            abi.encodeCall(
                ICounterpartyControllerLike.swapAsset_completeSwap,
                (assetIn, assetOut, amountIn)
            )
        );

        // Removes what is left of this swap's approval, but never raises the allowance, so an
        // earlier approval that was spent during the call is not granted again.
        if (IERC20Like(assetOut).allowance(proxy, counterpartyProxy) > existingAllowance) {
            ApproveLib.approve(assetOut, proxy, counterpartyProxy, existingAllowance);
        }

        uint256 amountOutReceived =
            IERC20Like(assetOut).balanceOf(counterpartyProxy) - startingAssetsOutBalance;

        require(amountOutReceived == amountOut, "SwapAssetFacet/amountOut-mismatch");

        // The counterparty must approve at least `amountIn` during the call
        require(
            IERC20Like(assetIn).allowance(counterpartyProxy, proxy)
                >= startingAllowanceIn + amountIn,
            "SwapAssetFacet/amountIn-mismatch"
        );

        uint256 startingAssetsInBalance = IERC20Like(assetIn).balanceOf(proxy);

        _transferFrom(assetIn, counterpartyProxy, amountIn);

        uint256 amountInReceived = IERC20Like(assetIn).balanceOf(proxy) - startingAssetsInBalance;

        require(amountInReceived == amountIn, "SwapAssetFacet/amountIn-mismatch");

        emit SwapAssetInitiateSwap(counterpartyProxy, assetOut, assetIn, amountOut, amountIn);
    }

    /// @inheritdoc ISwapAssetFacet
    function completeSwap(address assetOut, address assetIn, uint256 amountOut)
        external
        override
        nonReentrant
    {
        address counterpartyProxy = msg.sender;

        // Does not have a hasRole check, but is permissioned through rate limit key derivation
        // as msg.sender has to be the counterparty proxy.
        _decreaseRateLimit(
            getCompleteSwapRateLimitKey(assetOut, counterpartyProxy, assetIn),
            amountOut
        );

        uint256 amountIn = _convertAmount(assetOut, assetIn, amountOut);

        _tryIncreaseRateLimit(
            getCompleteSwapRateLimitKey(assetIn, counterpartyProxy, assetOut),
            amountIn
        );

        address proxy = _getSharedControllerStorage().proxy;

        // Clear error, as some tokens (e.g. USDT) revert without a message.
        require(
            IERC20Like(assetIn).allowance(counterpartyProxy, proxy) >= amountIn,
            "SwapAssetFacet/amountIn-mismatch"
        );

        _transferFrom(assetIn, counterpartyProxy, amountIn);

        // Adds to the existing allowance, so an unclaimed approval from an earlier swap is kept.
        ApproveLib.approve(
            assetOut,
            proxy,
            counterpartyProxy,
            IERC20Like(assetOut).allowance(proxy, counterpartyProxy) + amountOut
        );

        emit SwapAssetCompleteSwap(counterpartyProxy, assetOut, assetIn, amountOut, amountIn);
    }

    /**********************************************************************************************/
    /*** External View/Pure Functions                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc ISwapAssetFacet
    function getInitiateSwapRateLimitKey(
        address assetOut,
        address counterpartyProxy,
        address counterpartyController,
        address assetIn
    )
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressAddressAddressAddressKey(
            _LIMIT_SWAP_INITIATE,
            assetOut,
            counterpartyProxy,
            counterpartyController,
            assetIn
        );
    }

    /// @inheritdoc ISwapAssetFacet
    function getCompleteSwapRateLimitKey(
        address assetOut,
        address counterpartyProxy,
        address assetIn
    )
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressAddressAddressKey(
            _LIMIT_SWAP_COMPLETE,
            assetOut,
            counterpartyProxy,
            assetIn
        );
    }

    /**********************************************************************************************/
    /*** Internal Interactive Functions                                                         ***/
    /**********************************************************************************************/

    function _transferFrom(address assetIn, address counterpartyProxy, uint256 amount) internal {
        address proxy = _getSharedControllerStorage().proxy;

        bytes memory returnData = IALMProxy(proxy).doCall(
            assetIn,
            abi.encodeCall(IERC20Like.transferFrom, (counterpartyProxy, proxy, amount))
        );

        require(
            returnData.length == 0 || (returnData.length == 32 && abi.decode(returnData, (bool))),
            "SwapAssetFacet/transfer-from-failed"
        );
    }

    /**********************************************************************************************/
    /*** Internal View/Pure Functions                                                           ***/
    /**********************************************************************************************/

    // Converts an amount of assetFrom to the equivalent 1:1 amount of assetTo, reverting if the
    // precision would be lost.
    function _convertAmount(address assetFrom, address assetTo, uint256 amount)
        internal
        view
        returns (uint256)
    {
        uint256 decimalsFrom = IERC20Like(assetFrom).decimals();
        uint256 decimalsTo   = IERC20Like(assetTo).decimals();

        if (decimalsFrom <= decimalsTo) return amount * 10 ** (decimalsTo - decimalsFrom);

        uint256 scale = 10 ** (decimalsFrom - decimalsTo);

        require(amount % scale == 0, "SwapAssetFacet/precision-loss");

        return amount / scale;
    }

}
