// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Currency } from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/types/Currency.sol";
import { PoolId }   from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/types/PoolId.sol";
import { PoolKey }  from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/types/PoolKey.sol";

import {
    IPoolManager
} from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/interfaces/IPoolManager.sol";

import { FullMath } from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/FullMath.sol";
import { TickMath } from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/TickMath.sol";

import {
    StateLibrary
} from "../../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/StateLibrary.sol";

import { IV4Router } from "../../../lib/uniswap-v4-periphery/src/interfaces/IV4Router.sol";
import { Actions }   from "../../../lib/uniswap-v4-periphery/src/libraries/Actions.sol";

import {
    PositionInfo
} from "../../../lib/uniswap-v4-periphery/src/libraries/PositionInfoLibrary.sol";

import { ApproveLib }                            from "../../libraries/ApproveLib.sol";
import { makeAddressBytes32Key, makeBytes32Key } from "../../libraries/RateLimitHelpers.sol";

import { IALMProxy } from "../../interfaces/IALMProxy.sol";

import { IFacet } from "../IFacet.sol";

import { Facet } from "../Facet.sol";

import { IUniswapV4Facet } from "./IUniswapV4Facet.sol";

interface IERC20Like {

    function approve(address spender, uint256 amount) external returns (bool);

    function balanceOf(address account) external view returns (uint256);

    function decimals() external view returns (uint8);

}

interface IERC4626Like {

    function asset() external view returns (address);

    function convertToAssets(uint256 shares) external view returns (uint256 assets);

}

interface IPermit2Like {

    function approve(address token, address spender, uint160 amount, uint48 expiration) external;

}

interface IPositionManagerLike {

    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;

    function getPoolAndPositionInfo(uint256 tokenId)
        external
        view
        returns (PoolKey memory, PositionInfo);

    function nextTokenId() external view returns (uint256);

    function poolKeys(bytes25 poolId) external view returns (PoolKey memory);

    function poolManager() external view returns (address);

    function ownerOf(uint256 tokenId) external view returns (address);

}

interface IUniversalRouterLike {

    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external;

}

contract UniswapV4Facet is IUniswapV4Facet, Facet {

    /**********************************************************************************************/
    /*** Facet Storage Domain                                                                   ***/
    /**********************************************************************************************/

    /// @custom:storage-location erc7201:sky.pau.storage.UniswapV4Facet.v2
    struct FacetStorage {
        mapping (bytes32 poolId => uint256     maxSlippage) maxSlippages; // 1e18 precision
        mapping (bytes32 poolId => TickLimits  limits)      tickLimits;
        mapping (address token  => TokenConfig config)      tokenConfigs;
    }

    // keccak256(abi.encode(uint256(keccak256("sky.pau.storage.UniswapV4Facet.v2")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant FACET_STORAGE_LOCATION =
        0xb1648ee3811ece48155ac3b52c4a65753ce7c5511a1f991349e908df7d7cc700;

    function _getFacetStorage() internal pure returns (FacetStorage storage $) {
        assembly {
            $.slot := FACET_STORAGE_LOCATION
        }
    }

    /**********************************************************************************************/
    /*** Constants                                                                              ***/
    /**********************************************************************************************/

    bytes32 internal constant _LIMIT_DEPOSIT  = keccak256("LIMIT_UNISWAP_V4_DEPOSIT");
    bytes32 internal constant _LIMIT_SWAP     = keccak256("LIMIT_UNISWAP_V4_SWAP");
    bytes32 internal constant _LIMIT_WITHDRAW = keccak256("LIMIT_UNISWAP_V4_WITHDRAW");

    /// @inheritdoc IFacet
    string public constant override VERSION = "2.0.0";

    uint256 internal constant _V4_SWAP = 0x10;

    uint256 internal constant _USD_PRICE_SAMPLE_SCALE = 1e18;

    /**********************************************************************************************/
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IUniswapV4Facet
    address public immutable override permit2;

    /// @inheritdoc IUniswapV4Facet
    address public immutable override positionManager;

    /// @inheritdoc IUniswapV4Facet
    address public immutable override router;

    /**********************************************************************************************/
    /*** Constructor                                                                            ***/
    /**********************************************************************************************/

    constructor(address permit2_, address positionManager_, address router_) {
        require(permit2_         != address(0), "UniswapV4Facet/zero-permit2");
        require(positionManager_ != address(0), "UniswapV4Facet/zero-position-manager");
        require(router_          != address(0), "UniswapV4Facet/zero-router");

        permit2         = permit2_;
        positionManager = positionManager_;
        router          = router_;
    }

    /**********************************************************************************************/
    /*** External Interactive Admin Functions                                                   ***/
    /**********************************************************************************************/

    /// @inheritdoc IUniswapV4Facet
    function setMaxSlippage(bytes32 poolId, uint256 maxSlippage)
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(poolId != bytes32(0), "UniswapV4Facet/zero-pool-id");

        require(maxSlippage <= 1e18, "UniswapV4Facet/invalid-max-slippage");

        emit UniswapV4MaxSlippageSet(poolId, _getFacetStorage().maxSlippages[poolId] = maxSlippage);
    }

    /// @inheritdoc IUniswapV4Facet
    function setTickLimits(
        bytes32 poolId,
        uint256 tickLowerMinUsdPrice,
        uint256 tickUpperMaxUsdPrice,
        uint24  maxTickSpacing
    )
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(poolId != bytes32(0), "UniswapV4Facet/zero-pool-id");

        require(
            (
                (tickLowerMinUsdPrice == 0) &&
                (tickUpperMaxUsdPrice == 0) &&
                (maxTickSpacing       == 0)
            ) ||
            ((maxTickSpacing > 0) && (tickLowerMinUsdPrice < tickUpperMaxUsdPrice)),
            "UniswapV4Facet/invalid-ticks"
        );

        _getFacetStorage().tickLimits[poolId] = TickLimits({
            tickLowerMinUsdPrice : tickLowerMinUsdPrice,
            tickUpperMaxUsdPrice : tickUpperMaxUsdPrice,
            maxTickSpacing       : maxTickSpacing
        });

        emit UniswapV4TickLimitsSet(
            poolId,
            tickLowerMinUsdPrice,
            tickUpperMaxUsdPrice,
            maxTickSpacing
        );
    }

    /// @inheritdoc IUniswapV4Facet
    function setTokenConfig(address token, TokenKind kind, uint256 maxGrowthPerYear)
        external
        override
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(token != address(0), "UniswapV4Facet/zero-token");

        address asset;
        uint256 refUsdPrice;

        if (kind == TokenKind.VAULT) {
            require(
                maxGrowthPerYear > 0 && maxGrowthPerYear <= 1e18,
                "UniswapV4Facet/invalid-max-growth"
            );

            asset = IERC4626Like(token).asset();

            // Only single-level vaults over a USD-pegged asset are supported, as the underlying
            // asset is valued at par.
            require(!_isVault(asset), "UniswapV4Facet/nested-vault");

            refUsdPrice = _getVaultUsdPrice(token, asset);

            require(
                refUsdPrice != 0 && refUsdPrice <= type(uint128).max,
                "UniswapV4Facet/invalid-usd-price"
            );
        } else {
            require(maxGrowthPerYear == 0, "UniswapV4Facet/invalid-max-growth");

            // Sanity check against configuring a vault as a token valued at par.
            // NOTE: This can not detect yield-bearing tokens that do not expose their exchange
            //       rate through `convertToAssets` (e.g. bridged vault shares), which must never
            //       be configured as `PEGGED`.
            require(kind == TokenKind.NONE || !_isVault(token), "UniswapV4Facet/token-is-vault");
        }

        _getFacetStorage().tokenConfigs[token] = TokenConfig({
            kind             : kind,
            asset            : asset,
            refTimestamp     : kind == TokenKind.VAULT ? uint48(block.timestamp) : 0,
            refUsdPrice      : uint128(refUsdPrice),
            maxGrowthPerYear : uint128(maxGrowthPerYear)
        });

        emit UniswapV4TokenConfigSet(token, kind, asset, refUsdPrice, maxGrowthPerYear);
    }

    /**********************************************************************************************/
    /*** External Interactive Allocator Functions                                               ***/
    /**********************************************************************************************/

    /// @inheritdoc IUniswapV4Facet
    function mintPosition(
        bytes32 poolId,
        int24   tickLower,
        int24   tickUpper,
        uint128 liquidity,
        uint128 amount0Max,
        uint128 amount1Max
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        PoolKey memory poolKey = _getPoolKeyFromPoolId(poolId);

        _requirePoolIdMatch(poolId, poolKey);

        _syncRefUsdPrices(poolKey);

        _checkUsdPrices(poolId, poolKey, tickLower, tickUpper);

        bytes memory callData = _getMintCalldata({
            poolKey    : poolKey,
            tickLower  : tickLower,
            tickUpper  : tickUpper,
            liquidity  : liquidity,
            amount0Max : amount0Max,
            amount1Max : amount1Max
        });

        ( uint128 amount0, uint128 amount1 ) = _increaseLiquidity({
            poolId     : poolId,
            token0     : Currency.unwrap(poolKey.currency0),
            token1     : Currency.unwrap(poolKey.currency1),
            amount0Max : amount0Max,
            amount1Max : amount1Max,
            callData   : callData
        });

        emit UniswapV4MintPosition(
            poolId,
            IPositionManagerLike(positionManager).nextTokenId() - 1,
            tickLower,
            tickUpper,
            liquidity,
            amount0,
            amount1
        );
    }

    /// @inheritdoc IUniswapV4Facet
    function increasePosition(
        bytes32 poolId,
        uint256 tokenId,
        uint128 liquidityIncrease,
        uint128 amount0Max,
        uint128 amount1Max
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        // Must not increase liquidity on a position that is not owned by the ALMProxy.
        require(
            IPositionManagerLike(positionManager).ownerOf(tokenId) ==
            _getSharedControllerStorage().proxy,
            "UniswapV4Facet/non-proxy-position"
        );

        ( PoolKey memory poolKey, PositionInfo info ) = _getPoolKeyAndPositionInfo(tokenId);

        _requirePoolIdMatch(poolId, poolKey);

        _syncRefUsdPrices(poolKey);

        // Since funds are being added to the position, the ticks of the position need to be checked
        // against the current constraints, since it's possible the position was minted under
        // outdated tick limits, or was transferred to the proxy.
        _checkUsdPrices(poolId, poolKey, info.tickLower(), info.tickUpper());

        bytes memory callData = _getIncreaseLiquidityCallData({
            poolKey           : poolKey,
            tokenId           : tokenId,
            liquidityIncrease : liquidityIncrease,
            amount0Max        : amount0Max,
            amount1Max        : amount1Max
        });

        ( uint128 amount0, uint128 amount1 ) = _increaseLiquidity({
            poolId     : poolId,
            token0     : Currency.unwrap(poolKey.currency0),
            token1     : Currency.unwrap(poolKey.currency1),
            amount0Max : amount0Max,
            amount1Max : amount1Max,
            callData   : callData
        });

        emit UniswapV4IncreasePosition(poolId, tokenId, liquidityIncrease, amount0, amount1);
    }

    /// @inheritdoc IUniswapV4Facet
    function decreasePosition(
        bytes32 poolId,
        uint256 tokenId,
        uint128 liquidityDecrease,
        uint128 amount0Min,
        uint128 amount1Min
    )
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        PoolKey memory poolKey = _getPoolKeyFromTokenId(tokenId);

        // NOTE: No need to check the token ownership here, as the proxy will be defined as the
        //       recipient of the tokens, so the worst case is that another account's position is
        //       decreased or closed by the proxy.
        _requirePoolIdMatch(poolId, poolKey);

        bytes memory callData = _getDecreaseLiquidityCallData({
            poolKey           : poolKey,
            tokenId           : tokenId,
            liquidityDecrease : liquidityDecrease,
            amount0Min        : amount0Min,
            amount1Min        : amount1Min
        });

        ( uint128 amount0, uint128 amount1 ) = _decreaseLiquidity({
            poolId   : poolId,
            token0   : Currency.unwrap(poolKey.currency0),
            token1   : Currency.unwrap(poolKey.currency1),
            callData : callData
        });

        emit UniswapV4DecreasePosition(poolId, tokenId, liquidityDecrease, amount0, amount1);
    }

    /// @inheritdoc IUniswapV4Facet
    function swap(bytes32 poolId, address tokenIn, uint128 amountIn, uint128 amountOutMin)
        external
        override
        nonReentrant
        onlyRole(ALLOCATOR_ROLE)
    {
        uint256 maxSlippage = _getFacetStorage().maxSlippages[poolId];

        require(maxSlippage != 0, "UniswapV4Facet/max-slippage-not-set");

        PoolKey memory poolKey = _getPoolKeyFromPoolId(poolId);

        _requirePoolIdMatch(poolId, poolKey);

        require(
            tokenIn == Currency.unwrap(poolKey.currency0) ||
            tokenIn == Currency.unwrap(poolKey.currency1),
            "UniswapV4Facet/invalid-tokenIn"
        );

        // NOTE: Rate limit decrease does not account for the net amount of tokenIn actually taken.
        _decreaseRateLimit(getSwapRateLimitKey(poolId, tokenIn), amountIn);

        address tokenOut = tokenIn == Currency.unwrap(poolKey.currency0)
            ? Currency.unwrap(poolKey.currency1)
            : Currency.unwrap(poolKey.currency0);

        _syncRefUsdPrices(poolKey);

        // NOTE: Both sides are compared in USD terms, so that ERC4626 share tokens are valued at
        //       their underlying asset value (e.g. 1 sUSDS = 1.05 USDS = 1.05 USD). Both tokens
        //       are required to be configured, and vault exchange rates are required to be within
        //       their allowed USD price range, which bounds the effect of a manipulated
        //       `convertToAssets` on this check.
        require(
            _getUsdValue(tokenOut, amountOutMin, true) * 1e18 >=
            _getUsdValue(tokenIn, amountIn, true) * maxSlippage,
            "UniswapV4Facet/amountOutMin-too-low"
        );

        bytes memory callData = _getSwapCallData({
            poolKey      : poolKey,
            tokenIn      : tokenIn,
            tokenOut     : tokenOut,
            amountIn     : amountIn,
            amountOutMin : amountOutMin
        });

        uint128 amountOut = _swap({
            poolId   : poolId,
            tokenIn  : tokenIn,
            tokenOut : tokenOut,
            amountIn : amountIn,
            callData : callData
        });

        require(amountOut >= amountOutMin, "UniswapV4Facet/amountOutMin-not-met");

        emit UniswapV4Swap(poolId, tokenIn, tokenOut, amountIn, amountOut);
    }

    /**********************************************************************************************/
    /*** External View/Pure Functions                                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IUniswapV4Facet
    function getAggregateDepositRateLimitKey(bytes32 poolId)
        public
        pure
        override
        returns (bytes32)
    {
        return makeBytes32Key(_LIMIT_DEPOSIT, poolId);
    }

    /// @inheritdoc IUniswapV4Facet
    function getAssetDepositRateLimitKey(bytes32 poolId, address token)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_DEPOSIT, token, poolId);
    }

    /// @inheritdoc IUniswapV4Facet
    function getMaxSlippage(bytes32 poolId) external view override returns (uint256) {
        return _getFacetStorage().maxSlippages[poolId];
    }

    /// @inheritdoc IUniswapV4Facet
    function getSwapRateLimitKey(bytes32 poolId, address token)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_SWAP, token, poolId);
    }

    /// @inheritdoc IUniswapV4Facet
    function getTickLimits(bytes32 poolId)
        external
        view
        override
        returns (uint256 tickLowerMinUsdPrice, uint256 tickUpperMaxUsdPrice, uint24 maxTickSpacing)
    {
        TickLimits storage tickLimits = _getFacetStorage().tickLimits[poolId];

        return (
            tickLimits.tickLowerMinUsdPrice,
            tickLimits.tickUpperMaxUsdPrice,
            tickLimits.maxTickSpacing
        );
    }

    /// @inheritdoc IUniswapV4Facet
    function getTokenConfig(address token)
        external
        view
        override
        returns (
            TokenKind kind,
            address   asset,
            uint256   refUsdPrice,
            uint256   refTimestamp,
            uint256   maxGrowthPerYear
        )
    {
        TokenConfig storage config = _getFacetStorage().tokenConfigs[token];

        return (
            config.kind,
            config.asset,
            config.refUsdPrice,
            config.refTimestamp,
            config.maxGrowthPerYear
        );
    }

    /// @inheritdoc IUniswapV4Facet
    function getUsdPriceLimits(address token)
        external
        view
        override
        returns (uint256 minUsdPrice, uint256 maxUsdPrice)
    {
        TokenConfig storage config = _getFacetStorage().tokenConfigs[token];

        if (config.kind != TokenKind.VAULT) return (0, 0);

        return (config.refUsdPrice, _getMaxUsdPrice(config));
    }

    /// @inheritdoc IUniswapV4Facet
    function getAggregateWithdrawRateLimitKey(bytes32 poolId)
        public
        pure
        override
        returns (bytes32)
    {
        return makeBytes32Key(_LIMIT_WITHDRAW, poolId);
    }

    /// @inheritdoc IUniswapV4Facet
    function getAssetWithdrawRateLimitKey(bytes32 poolId, address token)
        public
        pure
        override
        returns (bytes32)
    {
        return makeAddressBytes32Key(_LIMIT_WITHDRAW, token, poolId);
    }

    /**********************************************************************************************/
    /*** Internal Interactive Functions                                                         ***/
    /**********************************************************************************************/

    function _approveWithPermit2(address token, address spender, uint128 amount) internal {
        address proxy = _getSharedControllerStorage().proxy;

        // Approve the Permit2 contract to spend the amount of token.
        ApproveLib.approve(token, proxy, permit2, amount);

        // Approve the spender to spend the token via Permit2.
        IALMProxy(proxy).doCall(
            permit2,
            abi.encodeCall(
                IPermit2Like.approve,
                (token, spender, uint160(amount), uint48(block.timestamp))
            )
        );
    }

    function _increaseLiquidity(
        bytes32        poolId,
        address        token0,
        address        token1,
        uint128        amount0Max,
        uint128        amount1Max,
        bytes   memory callData
    )
        internal
        returns (uint128 amount0, uint128 amount1)
    {
        _approveWithPermit2(token0, positionManager, amount0Max);
        _approveWithPermit2(token1, positionManager, amount1Max);

        // Get token balances before liquidity increase.
        uint256 startingBalance0 = _getProxyBalance(token0);
        uint256 startingBalance1 = _getProxyBalance(token1);

        // Perform action
        IALMProxy(_getSharedControllerStorage().proxy).doCall(positionManager, callData);

        // Get token balances after liquidity increase.
        uint256 endingBalance0 = _getProxyBalance(token0);
        uint256 endingBalance1 = _getProxyBalance(token1);

        // Account for the theoretical possibility of receiving tokens when adding liquidity by
        // using a clamped subtraction.
        // NOTE: The aggregate amount is used for aggregate deposit rate limit decrease, which makes
        //       the assumption that the tokens (or their underlying assets, for ERC4626 tokens) are
        //       pegged and valued equally.
        //       (i.e. 1.000000 USDT = 1.000000000000000000 USDS = 1 USD).
        uint256 aggregateAmount = _clampedSub(
            _getUsdValue(token0, startingBalance0, true) +
            _getUsdValue(token1, startingBalance1, true),
            _getUsdValue(token0, endingBalance0,   true) +
            _getUsdValue(token1, endingBalance1,   true)
        );

        // NOTE: Rate limit decrease is net of any token0 or token1 received due to fees.
        _decreaseRateLimit(getAggregateDepositRateLimitKey(poolId), aggregateAmount);

        amount0 = uint128(_clampedSub(startingBalance0, endingBalance0));
        amount1 = uint128(_clampedSub(startingBalance1, endingBalance1));

        _decreaseRateLimit(getAssetDepositRateLimitKey(poolId, token0), amount0);
        _decreaseRateLimit(getAssetDepositRateLimitKey(poolId, token1), amount1);

        // Reset approvals for token0 and token1.
        _approveWithPermit2(token0, positionManager, 0);
        _approveWithPermit2(token1, positionManager, 0);
    }

    function _decreaseLiquidity(
        bytes32        poolId,
        address        token0,
        address        token1,
        bytes   memory callData
    )
        internal
        returns (uint128 amount0, uint128 amount1)
    {
        // Get token balances before liquidity decrease.
        uint256 startingBalance0 = _getProxyBalance(token0);
        uint256 startingBalance1 = _getProxyBalance(token1);

        // Perform action.
        IALMProxy(_getSharedControllerStorage().proxy).doCall(positionManager, callData);

        // Get token balances after liquidity decrease.
        amount0 = uint128(_getProxyBalance(token0) - startingBalance0);
        amount1 = uint128(_getProxyBalance(token1) - startingBalance1);

        // NOTE: The aggregate amount is used for aggregate withdrawal rate limit decrease, which
        //       makes the assumption that the tokens (or their underlying assets, for ERC4626
        //       tokens) are pegged and valued equally.
        //       (i.e. 1.000000 USDT = 1.000000000000000000 USDS = 1 USD).
        // NOTE: Vault USD prices are clamped to the allowed USD price range here, so that
        //       withdrawals are not blocked by a vault exchange rate that is outside of its range
        //       or can not be queried.
        uint256 aggregateAmount =
            _getUsdValue(token0, amount0, false) +
            _getUsdValue(token1, amount1, false);

        // NOTE: Rate limit decrease includes any token0 or token1 received due to fees.
        _decreaseRateLimit(getAggregateWithdrawRateLimitKey(poolId),     aggregateAmount);
        _decreaseRateLimit(getAssetWithdrawRateLimitKey(poolId, token0), amount0);
        _decreaseRateLimit(getAssetWithdrawRateLimitKey(poolId, token1), amount1);
    }

    function _swap(
        bytes32        poolId,
        address        tokenIn,
        address        tokenOut,
        uint128        amountIn,
        bytes   memory callData
    )
        internal
        returns (uint128 amountOut)
    {
        _approveWithPermit2(tokenIn, router, amountIn);

        uint256 startingBalance = _getProxyBalance(tokenOut);

        // Perform action.
        IALMProxy(_getSharedControllerStorage().proxy).doCall(router, callData);

        // Reset approval of Permit2 in tokenIn.
        _approveWithPermit2(tokenIn, router, 0);

        return uint128(_getProxyBalance(tokenOut) - startingBalance);
    }

    /// @dev Validates the current USD price of both tokens of the pool against their allowed
    ///      ranges, and moves the reference USD prices of vault tokens up to the current ones.
    function _syncRefUsdPrices(PoolKey memory poolKey) internal {
        _syncRefUsdPrice(Currency.unwrap(poolKey.currency0));
        _syncRefUsdPrice(Currency.unwrap(poolKey.currency1));
    }

    /// @dev Moves the reference USD price of a vault token up to its current USD price, which is
    ///      required to be within the allowed range. As the max USD price grows with the time
    ///      elapsed since the reference was recorded, re-anchoring keeps the allowed range narrow
    ///      (i.e. bounded by the time since the token was last used). As every move resets the
    ///      growth allowance on top of the moved reference, the cumulative growth compounds, and is
    ///      bounded by `exp(maxGrowthPerYear)` per year, no matter how often the reference is moved.
    ///      The reference never moves down, as that would allow the USD price to be walked down
    ///      step by step.
    function _syncRefUsdPrice(address token) internal {
        TokenConfig storage config = _getFacetStorage().tokenConfigs[token];

        // NOTE: Tokens that are not configured are rejected by `_getUsdPrice`.
        if (config.kind != TokenKind.VAULT) return;

        uint256 usdPrice    = _getVaultUsdPrice(token, config.asset);
        uint256 refUsdPrice = config.refUsdPrice;

        require(
            usdPrice >= refUsdPrice && usdPrice <= _getMaxUsdPrice(config),
            "UniswapV4Facet/usd-price-out-of-bounds"
        );

        // NOTE: The timestamp is not moved when the USD price did not change, so that vaults
        //       that accrue yield in steps keep accumulating their growth allowance.
        if (usdPrice == refUsdPrice) return;

        // NOTE: The max USD price can exceed a `uint128`, so the cast is checked explicitly.
        require(usdPrice <= type(uint128).max, "UniswapV4Facet/invalid-usd-price");

        config.refUsdPrice  = uint128(usdPrice);
        config.refTimestamp = uint48(block.timestamp);

        emit UniswapV4RefUsdPriceUpdated(token, usdPrice);
    }

    /**********************************************************************************************/
    /*** Internal View/Pure Functions                                                           ***/
    /**********************************************************************************************/

    /// @dev Validates the ticks of a position and the current price of the pool, both in USD terms.
    function _checkUsdPrices(
        bytes32        poolId,
        PoolKey memory poolKey,
        int24          tickLower,
        int24          tickUpper
    )
        internal
        view
    {
        // Prices are checked in USD terms, i.e. the USD value of token1 per 1 USD of token0
        // (1e18 = both sides valued equally), so that the limits are independent of the decimals
        // of the tokens and do not need to be updated as vault yield accrues.
        // A raw price (token1 base units per token0 base unit) is converted by the ratio of the USD
        // values of one base unit of each token, where one whole token (`unit`) is worth
        // `usdPrice`:
        //
        //   usdPrice = rawPrice * (usdPrice1 / unit1) / (usdPrice0 / unit0)
        //
        // NOTE: Both tokens are required to be configured, and vault USD prices are required to be
        //       within their allowed range, which bounds the effect of a manipulated
        //       `convertToAssets` on these checks to the width of that range.
        ( uint256 unit0, uint256 usdPrice0 ) =
            _getUsdPrice(Currency.unwrap(poolKey.currency0), true);

        ( uint256 unit1, uint256 usdPrice1 ) =
            _getUsdPrice(Currency.unwrap(poolKey.currency1), true);

        uint256 numerator   = usdPrice1 * unit0;
        uint256 denominator = usdPrice0 * unit1;

        _checkTickLimits(poolId, tickLower, tickUpper, numerator, denominator);
        _checkPoolPrice(poolId, numerator, denominator);
    }

    function _checkTickLimits(
        bytes32 poolId,
        int24   tickLower,
        int24   tickUpper,
        uint256 numerator,
        uint256 denominator
    )
        internal
        view
    {
        TickLimits storage tickLimits = _getFacetStorage().tickLimits[poolId];

        require(tickLimits.maxTickSpacing != 0, "UniswapV4Facet/tickLimits-not-set");
        require(tickLower < tickUpper,          "UniswapV4Facet/ticks-misordered");

        // NOTE: No separate width limit in USD terms is needed, as converting prices into USD
        //       terms scales all of them by the same factor (i.e. shifts all ticks by the same
        //       offset), so `maxTickSpacing` bounds the width in both terms.
        require(
            uint256(int256(tickUpper) - int256(tickLower)) <= tickLimits.maxTickSpacing,
            "UniswapV4Facet/tickSpacing-too-wide"
        );

        // The position's converted prices are rounded in the direction that is most restrictive.
        require(
            _getUsdPriceAtSqrtPrice(
                TickMath.getSqrtPriceAtTick(tickLower),
                numerator,
                denominator,
                false
            ) >= tickLimits.tickLowerMinUsdPrice,
            "UniswapV4Facet/tickLower-usd-price-too-low"
        );

        require(
            _getUsdPriceAtSqrtPrice(
                TickMath.getSqrtPriceAtTick(tickUpper),
                numerator,
                denominator,
                true
            ) <= tickLimits.tickUpperMaxUsdPrice,
            "UniswapV4Facet/tickUpper-usd-price-too-high"
        );
    }

    /// @dev Validates that the current price of the pool, in USD terms, does not deviate from the
    ///      peg (1e18, i.e. both sides valued equally) by more than `maxSlippage`, the same
    ///      tolerance that is applied to swaps. Liquidity that is added while the pool price is
    ///      pushed away from the peg is deposited in the wrong proportions, and loses value to
    ///      whoever swaps the pool back, so `amount0Max` and `amount1Max` alone do not protect
    ///      against a manipulated pool price.
    function _checkPoolPrice(bytes32 poolId, uint256 numerator, uint256 denominator)
        internal
        view
    {
        uint256 maxSlippage = _getFacetStorage().maxSlippages[poolId];

        require(maxSlippage != 0, "UniswapV4Facet/max-slippage-not-set");

        ( uint160 sqrtPriceX96, , , ) = StateLibrary.getSlot0(
            IPoolManager(IPositionManagerLike(positionManager).poolManager()),
            PoolId.wrap(poolId)
        );

        // The pool's converted price is rounded in the direction that is most restrictive.
        require(
            _getUsdPriceAtSqrtPrice(sqrtPriceX96, numerator, denominator, false) >= maxSlippage,
            "UniswapV4Facet/pool-usd-price-too-low"
        );

        require(
            _getUsdPriceAtSqrtPrice(sqrtPriceX96, numerator, denominator, true) <=
            1e36 / maxSlippage,
            "UniswapV4Facet/pool-usd-price-too-high"
        );
    }

    function _clampedSub(uint256 a, uint256 b) internal pure returns (uint256 c) {
        return a > b ? a - b : 0;
    }

    function _getProxyBalance(address token) internal view returns (uint256 balance) {
        return IERC20Like(token).balanceOf(_getSharedControllerStorage().proxy);
    }

    function _getMintCalldata(
        PoolKey memory poolKey,
        int24          tickLower,
        int24          tickUpper,
        uint128        liquidity,
        uint128        amount0Max,
        uint128        amount1Max
    )
        internal
        view
        returns (bytes memory callData)
    {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.MINT_POSITION),
            uint8(Actions.CLOSE_CURRENCY),
            uint8(Actions.CLOSE_CURRENCY)
        );

        bytes[] memory params = new bytes[](3);

        params[0] = abi.encode(
            poolKey,                             // Which pool to mint in
            tickLower,                           // Position's lower price bound
            tickUpper,                           // Position's upper price bound
            uint256(liquidity),                  // Amount of liquidity to mint
            amount0Max,                          // Maximum amount of token0 to use
            amount1Max,                          // Maximum amount of token1 to use
            _getSharedControllerStorage().proxy, // NFT recipient
            ""                                   // No hook data needed
        );

        params[1] = abi.encode(poolKey.currency0); // First token to close
        params[2] = abi.encode(poolKey.currency1); // Second token to close

        return _getModifyLiquiditiesCallData(actions, params);
    }

    function _getIncreaseLiquidityCallData(
        PoolKey memory poolKey,
        uint256        tokenId,
        uint128        liquidityIncrease,
        uint128        amount0Max,
        uint128        amount1Max
    )
        internal
        view
        returns (bytes memory callData)
    {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.INCREASE_LIQUIDITY),
            uint8(Actions.CLOSE_CURRENCY),
            uint8(Actions.CLOSE_CURRENCY)
        );

        bytes[] memory params = new bytes[](3);

        params[0] = abi.encode(
            tokenId,                     // Position to increase
            uint256(liquidityIncrease),  // Amount to add
            amount0Max,                  // Maximum token0 to spend
            amount1Max,                  // Maximum token1 to spend
            ""                           // No hook data needed
        );

        params[1] = abi.encode(poolKey.currency0); // First token to close
        params[2] = abi.encode(poolKey.currency1); // Second token to close

        return _getModifyLiquiditiesCallData(actions, params);
    }

    function _getDecreaseLiquidityCallData(
        PoolKey memory poolKey,
        uint256        tokenId,
        uint128        liquidityDecrease,
        uint128        amount0Min,
        uint128        amount1Min
    )
        internal
        view
        returns (bytes memory callData)
    {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.DECREASE_LIQUIDITY),
            uint8(Actions.TAKE_PAIR)
        );

        bytes[] memory params = new bytes[](2);

        params[0] = abi.encode(
            tokenId,                     // Position to decrease
            uint256(liquidityDecrease),  // Amount to remove
            amount0Min,                  // Minimum token0 to receive
            amount1Min,                  // Minimum token1 to receive
            ""                           // No hook data needed
        );

        params[1] = abi.encode(
            poolKey.currency0,                  // First token
            poolKey.currency1,                  // Second token
            _getSharedControllerStorage().proxy // Who receives the tokens
        );

        return _getModifyLiquiditiesCallData(actions, params);
    }

    function _getModifyLiquiditiesCallData(bytes memory actions, bytes[] memory params)
        internal
        view
        returns (bytes memory callData)
    {
        return abi.encodeCall(
            IPositionManagerLike.modifyLiquidities,
            (abi.encode(actions, params), block.timestamp)
        );
    }

    function _getSwapCallData(
        PoolKey memory poolKey,
        address        tokenIn,
        address        tokenOut,
        uint128        amountIn,
        uint128        amountOutMin
    )
        internal
        view
        returns (bytes memory callData)
    {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );

        bytes[] memory params = new bytes[](3);

        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey          : poolKey,
                zeroForOne       : tokenIn == Currency.unwrap(poolKey.currency0),
                amountIn         : amountIn,
                amountOutMinimum : amountOutMin,
                hookData         : bytes("")
            })
        );

        params[1] = abi.encode(tokenIn,  amountIn);
        params[2] = abi.encode(tokenOut, amountOutMin);

        // Combine actions and params into inputs.
        bytes[] memory inputs = new bytes[](1);

        inputs[0] = abi.encode(actions, params);

        return abi.encodeCall(
            IUniversalRouterLike.execute,
            (abi.encodePacked(uint8(_V4_SWAP)), inputs, block.timestamp)
        );
    }

    /// @dev Returns the USD price of one whole `token` (`unit`) with 1e18 precision. Reverts for
    ///      tokens that are not configured. Pegged tokens are valued at par. For vaults, the USD
    ///      price of one whole share (i.e. the exchange rate, with the underlying asset valued at
    ///      par) is validated against the allowed USD price range of the vault:
    ///      - If `strict`, the USD price must be within the range.
    ///      - Otherwise, the USD price is clamped to the range (using the reference USD price if
    ///        the exchange rate can not be queried).
    function _getUsdPrice(address token, bool strict)
        internal
        view
        returns (uint256 unit, uint256 usdPrice)
    {
        TokenConfig storage config = _getFacetStorage().tokenConfigs[token];

        unit = 10 ** IERC20Like(token).decimals();

        if (config.kind != TokenKind.VAULT) {
            require(config.kind == TokenKind.PEGGED, "UniswapV4Facet/token-not-configured");

            return (unit, 1e18);
        }

        address asset = config.asset;

        uint256 minUsdPrice = config.refUsdPrice;
        uint256 maxUsdPrice = _getMaxUsdPrice(config);

        if (strict) {
            usdPrice = _getVaultUsdPrice(token, asset);

            require(
                usdPrice >= minUsdPrice && usdPrice <= maxUsdPrice,
                "UniswapV4Facet/usd-price-out-of-bounds"
            );

            return (unit, usdPrice);
        }

        // NOTE: Sampled the same way as in `_getVaultUsdPrice`, so that the USD price is compared
        //       against the range with the same precision as the reference was recorded with.
        ( bool success, uint256 scaledAssets ) =
            _tryConvertToAssets(token, unit * _USD_PRICE_SAMPLE_SCALE);

        usdPrice = success ? scaledAssets / (10 ** IERC20Like(asset).decimals()) : minUsdPrice;

        if (usdPrice < minUsdPrice) return (unit, minUsdPrice);
        if (usdPrice > maxUsdPrice) return (unit, maxUsdPrice);
    }

    /// @dev Returns the max allowed USD price of one whole share of a vault, which grows linearly
    ///      with the time elapsed since the reference USD price was recorded.
    function _getMaxUsdPrice(TokenConfig storage config)
        internal
        view
        returns (uint256 maxUsdPrice)
    {
        uint256 refUsdPrice = config.refUsdPrice;

        // NOTE: Can not overflow, as `refUsdPrice < 2^128`, `maxGrowthPerYear <= 1e18 < 2^60` and
        //       the elapsed time is less than 2^48.
        return refUsdPrice + (
            refUsdPrice * config.maxGrowthPerYear * (block.timestamp - config.refTimestamp) /
            (1e18 * 365 days)
        );
    }

    /// @dev Returns the USD price of one whole share of `vault` (1e18 precision), i.e. its
    ///      exchange rate with the underlying asset valued at par.
    ///      NOTE: The price is sampled from `_USD_PRICE_SAMPLE_SCALE` whole shares, as the assets
    ///            of a single whole share only have the precision of the asset decimals. A price
    ///            that moves in such steps (e.g. 1 ppm for a 6 decimals asset) would jump above the
    ///            max USD price, which grows continuously from the (rounded down) reference.
    function _getVaultUsdPrice(address vault, address asset)
        internal
        view
        returns (uint256 usdPrice)
    {
        // usdPrice = (scaledAssets / assetUnit) * 1e18 / _USD_PRICE_SAMPLE_SCALE
        return
            IERC4626Like(vault).convertToAssets(
                10 ** IERC20Like(vault).decimals() * _USD_PRICE_SAMPLE_SCALE
            ) / (10 ** IERC20Like(asset).decimals());
    }

    /// @dev Returns the USD price (1e18 precision) at `sqrtPriceX96`, i.e. the raw price (token1
    ///      base units per token0 base unit, at most 224 bits in Q96 precision) scaled by
    ///      `numerator / denominator`, with every step rounded up if `roundUp`, and down otherwise.
    function _getUsdPriceAtSqrtPrice(
        uint256 sqrtPriceX96,
        uint256 numerator,
        uint256 denominator,
        bool    roundUp
    )
        internal
        pure
        returns (uint256 usdPrice)
    {
        if (roundUp) {
            return FullMath.mulDivRoundingUp(
                FullMath.mulDivRoundingUp(
                    FullMath.mulDivRoundingUp(sqrtPriceX96, sqrtPriceX96, 1 << 96),
                    numerator,
                    denominator
                ),
                1e18,
                1 << 96
            );
        }

        return FullMath.mulDiv(
            FullMath.mulDiv(
                FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 96),
                numerator,
                denominator
            ),
            1e18,
            1 << 96
        );
    }

    /// @dev Returns the USD value of `amount` of `token` with 1e18 precision, under the assumption
    ///      that `token` is either a USD-pegged token, or an ERC4626 vault with a USD-pegged
    ///      underlying asset. See `_getUsdPrice` for the meaning of `strict`.
    function _getUsdValue(address token, uint256 amount, bool strict)
        internal
        view
        returns (uint256 usdValue)
    {
        ( uint256 unit, uint256 usdPrice ) = _getUsdPrice(token, strict);

        return FullMath.mulDiv(amount, usdPrice, unit);
    }

    /// @dev Returns whether `token` behaves like an ERC4626 vault, by probing `convertToAssets`.
    ///      A token that does not implement it (and reverts) is considered not to be a vault.
    ///      NOTE: Only used as a sanity check when configuring tokens.
    function _isVault(address token) internal view returns (bool isVault) {
        ( isVault, ) = _tryConvertToAssets(token, 1);
    }

    function _tryConvertToAssets(address vault, uint256 shares)
        internal
        view
        returns (bool success, uint256 assets)
    {
        bytes memory data;

        ( success, data ) = vault.staticcall(
            abi.encodeCall(IERC4626Like.convertToAssets, (shares))
        );

        if (!success || data.length < 32) return (false, 0);

        return (true, abi.decode(data, (uint256)));
    }

    function _getPoolKeyAndPositionInfo(uint256 tokenId)
        internal
        view
        returns (PoolKey memory poolKey, PositionInfo info)
    {
        return IPositionManagerLike(positionManager).getPoolAndPositionInfo(tokenId);
    }

    function _getPoolKeyFromPoolId(bytes32 poolId) internal view returns (PoolKey memory poolKey) {
        return IPositionManagerLike(positionManager).poolKeys(bytes25(poolId));
    }

    function _getPoolKeyFromTokenId(uint256 tokenId)
        internal
        view
        returns (PoolKey memory poolKey)
    {
        (poolKey, ) = _getPoolKeyAndPositionInfo(tokenId);
    }

    function _requirePoolIdMatch(bytes32 poolId, PoolKey memory poolKey) internal pure {
        require(keccak256(abi.encode(poolKey)) == poolId, "UniswapV4Facet/poolKey-poolId-mismatch");
    }

}
