// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IFacet } from "../IFacet.sol";

/**
 * @title  IUniswapV4Facet
 * @notice PAU facet for interacting with Uniswap V4 pools. Supports minting, increasing, and
 *         decreasing concentrated liquidity positions, and exact-input token swaps.
 */
interface IUniswapV4Facet is IFacet {

    /**********************************************************************************************/
    /*** Enums                                                                                  ***/
    /**********************************************************************************************/

    /**
     * @dev   How a token is valued in USD terms.
     * @param NONE   Token is not configured, and can not be used by any action.
     * @param PEGGED USD-pegged token, where one whole token is valued at 1 USD.
     * @param VAULT  ERC4626 vault with a USD-pegged underlying asset, where one whole share is
     *               valued at its exchange rate (`convertToAssets`), with the asset valued at par.
     */
    enum TokenKind {
        NONE,
        PEGGED,
        VAULT
    }

    /**********************************************************************************************/
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    struct TickLimits {
        uint256 tickLowerMinUsdPrice;  // Min USD price at the lower tick (1e18 = peg)
        uint256 tickUpperMaxUsdPrice;  // Max USD price at the upper tick (1e18 = peg)
        uint24  maxTickSpacing;
    }

    struct TokenConfig {
        TokenKind kind;
        address   asset;             // Underlying asset of a vault, recorded at configuration
        uint48    refTimestamp;      // Timestamp at which `refUsdPrice` was recorded
        uint128   refUsdPrice;       // Reference USD price of one whole share (1e18 precision)
        uint128   maxGrowthPerYear;  // Max relative growth of the USD price per year (1e18 = 100%)
    }

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when a position's liquidity is decreased.
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tokenId           NFT token ID of the position.
     * @param  liquidityDecrease Amount of liquidity removed.
     * @param  amount0           Amount of token0 received.
     * @param  amount1           Amount of token1 received.
     */
    event UniswapV4DecreasePosition(
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        uint128         liquidityDecrease,
        uint128         amount0,
        uint128         amount1
    );

    /**
     * @notice Emitted when a position's liquidity is increased.
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tokenId           NFT token ID of the position.
     * @param  liquidityIncrease Amount of liquidity added.
     * @param  amount0           Amount of token0 deposited.
     * @param  amount1           Amount of token1 deposited.
     */
    event UniswapV4IncreasePosition(
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        uint128         liquidityIncrease,
        uint128         amount0,
        uint128         amount1
    );

    /**
     * @notice Emitted when the max slippage for a pool is updated.
     * @param  poolId      Uniswap V4 pool identifier.
     * @param  maxSlippage New max slippage in 1e18 precision (1e18 = no slippage).
     */
    event UniswapV4MaxSlippageSet(bytes32 indexed poolId, uint256 maxSlippage);

    /**
     * @notice Emitted when the swap max slippage for a pool is updated.
     * @param  poolId          Uniswap V4 pool identifier.
     * @param  swapMaxSlippage New swap max slippage in 1e18 precision (1e18 = no slippage).
     */
    event UniswapV4SwapMaxSlippageSet(bytes32 indexed poolId, uint256 swapMaxSlippage);

    /**
     * @notice Emitted when a new liquidity position is minted.
     * @param  poolId    Uniswap V4 pool identifier.
     * @param  tokenId   NFT token ID of the new position.
     * @param  tickLower Lower tick of the position range.
     * @param  tickUpper Upper tick of the position range.
     * @param  liquidity Amount of liquidity minted.
     * @param  amount0   Amount of token0 deposited.
     * @param  amount1   Amount of token1 deposited.
     */
    event UniswapV4MintPosition(
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        int24           tickLower,
        int24           tickUpper,
        uint128         liquidity,
        uint128         amount0,
        uint128         amount1
    );

    /**
     * @notice Emitted when a token swap is executed.
     * @param  poolId    Uniswap V4 pool identifier.
     * @param  tokenIn   Address of the input token.
     * @param  tokenOut  Address of the output token.
     * @param  amountIn  Amount of input tokens spent.
     * @param  amountOut Amount of output tokens received.
     */
    event UniswapV4Swap(
        bytes32 indexed poolId,
        address indexed tokenIn,
        address indexed tokenOut,
        uint128         amountIn,
        uint128         amountOut
    );

    /**
     * @notice Emitted when tick limits for a pool are updated.
     * @param  poolId               Uniswap V4 pool identifier.
     * @param  tickLowerMinUsdPrice Minimum allowed USD price (1e18 precision) at the lower tick.
     * @param  tickUpperMaxUsdPrice Maximum allowed USD price (1e18 precision) at the upper tick.
     * @param  maxTickSpacing       Maximum allowed tick spacing between lower and upper.
     */
    event UniswapV4TickLimitsSet(
        bytes32 indexed poolId,
        uint256         tickLowerMinUsdPrice,
        uint256         tickUpperMaxUsdPrice,
        uint24          maxTickSpacing
    );

    /**
     * @notice Emitted when the configuration of a token is set.
     * @param  token            Address of the token.
     * @param  kind             How the token is valued in USD terms.
     * @param  asset            Underlying asset of the vault (zero address for non-vault tokens).
     * @param  refUsdPrice      Reference USD price of one whole share, recorded from the vault at
     *                          the time of the configuration (1e18 precision, zero for non-vault
     *                          tokens).
     * @param  maxGrowthPerYear Maximum relative growth of the USD price per year (1e18 = 100%).
     */
    event UniswapV4TokenConfigSet(
        address   indexed token,
        TokenKind         kind,
        address           asset,
        uint256           refUsdPrice,
        uint256           maxGrowthPerYear
    );

    /**
     * @notice Emitted when the reference USD price of a vault token is moved up to its current
     *         USD price, while minting, increasing or swapping.
     * @param  token       Address of the ERC4626 vault (share token).
     * @param  refUsdPrice New reference USD price of one whole share (1e18 precision).
     */
    event UniswapV4RefUsdPriceUpdated(address indexed token, uint256 refUsdPrice);

    /**********************************************************************************************/
    /*** Interactive Functions                                                                  ***/
    /**********************************************************************************************/

    /**
     * @notice Decreases the liquidity of an existing position.
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tokenId           NFT token ID of the position.
     * @param  liquidityDecrease Amount of liquidity to remove.
     * @param  amount0Min        Minimum amount of token0 to receive.
     * @param  amount1Min        Minimum amount of token1 to receive.
     */
    function decreasePosition(
        bytes32 poolId,
        uint256 tokenId,
        uint128 liquidityDecrease,
        uint128 amount0Min,
        uint128 amount1Min
    )
        external;

    /**
     * @notice Increases the liquidity of an existing position.
     * @dev    Requires the current price of the pool, in USD terms, to be within the max slippage
     *         of the pool from the peg (i.e. within `[maxSlippage, 1e36 / maxSlippage]`).
     *         Fees accrued by the position are collected to the proxy before the increase, without
     *         decreasing the withdraw rate limits, so that they are not netted against the
     *         increase, which always decreases the deposit rate limits in full.
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tokenId           NFT token ID of the position.
     * @param  liquidityIncrease Amount of liquidity to add.
     * @param  amount0Max        Maximum amount of token0 to spend.
     * @param  amount1Max        Maximum amount of token1 to spend.
     */
    function increasePosition(
        bytes32 poolId,
        uint256 tokenId,
        uint128 liquidityIncrease,
        uint128 amount0Max,
        uint128 amount1Max
    )
        external;

    /**
     * @notice Mints a new liquidity position in a Uniswap V4 pool.
     * @dev    Requires the current price of the pool, in USD terms, to be within the max slippage
     *         of the pool from the peg (i.e. within `[maxSlippage, 1e36 / maxSlippage]`).
     * @param  poolId     Uniswap V4 pool identifier.
     * @param  tickLower  Lower tick of the position range.
     * @param  tickUpper  Upper tick of the position range.
     * @param  liquidity  Amount of liquidity to mint.
     * @param  amount0Max Maximum amount of token0 to spend.
     * @param  amount1Max Maximum amount of token1 to spend.
     */
    function mintPosition(
        bytes32 poolId,
        int24   tickLower,
        int24   tickUpper,
        uint128 liquidity,
        uint128 amount0Max,
        uint128 amount1Max
    )
        external;

    /**
     * @notice Sets the max slippage for minting and increasing positions on a Uniswap V4 pool.
     * @dev    Applies to the deviation of the pool price from the peg (in USD terms) when minting
     *         or increasing positions. Setting it to zero disables minting and increasing for the
     *         pool. Swaps are bound separately (see `setSwapMaxSlippage`).
     * @param  poolId      Uniswap V4 pool identifier.
     * @param  maxSlippage Max slippage in 1e18 precision (1e18 = no slippage).
     */
    function setMaxSlippage(bytes32 poolId, uint256 maxSlippage) external;

    /**
     * @notice Sets the swap max slippage for a Uniswap V4 pool.
     * @dev    Bounds the USD value of the minimum output of a swap against the USD value of its
     *         input (see `setTokenConfig`), so it is intended for pools of like-valued assets.
     *         Setting it to zero disables swapping for the pool. In a depeg, buying the depegged
     *         token can still lose up to the size of the depeg.
     * @param  poolId          Uniswap V4 pool identifier.
     * @param  swapMaxSlippage Swap max slippage in 1e18 precision (1e18 = no slippage).
     */
    function setSwapMaxSlippage(bytes32 poolId, uint256 swapMaxSlippage) external;

    /**
     * @notice Sets the tick limits for liquidity positions on a pool.
     * @dev    `tickLowerMinUsdPrice` and `tickUpperMaxUsdPrice` are prices in USD terms, i.e. the
     *         USD value of token1 per 1 USD of token0 (1e18 = both sides valued equally, e.g.
     *         `0.99e18` and `1.01e18` for 1% around the peg). The price at each tick of a position
     *         is converted into USD terms using the decimals of the tokens and, for ERC4626
     *         tokens, their current exchange rate, so that the limits are independent of token
     *         decimals and do not need to be updated as yield accrues.
     *         `maxTickSpacing` is in raw pool ticks, which bounds the width of a position equally
     *         in USD terms, as the conversion scales all prices by the same factor.
     *         Pass all zeros to clear the limits, which disables minting and increasing positions.
     *         NOTE: The exchange rate of a vault token is accepted anywhere within its allowed USD
     *         price range (see `setTokenConfig`), so the limits should be sized with the width of
     *         that range in mind.
     * @param  poolId               Uniswap V4 pool identifier.
     * @param  tickLowerMinUsdPrice Minimum allowed USD price (1e18 precision) at the lower tick.
     * @param  tickUpperMaxUsdPrice Maximum allowed USD price (1e18 precision) at the upper tick.
     * @param  maxTickSpacing       Maximum allowed tick spacing between bounds.
     */
    function setTickLimits(
        bytes32 poolId,
        uint256 tickLowerMinUsdPrice,
        uint256 tickUpperMaxUsdPrice,
        uint24  maxTickSpacing
    )
        external;

    /**
     * @notice Sets how a token is valued in USD terms, used by all pools and swaps.
     * @dev    Every token of a pool must be configured for minting, increasing, decreasing and
     *         swapping, so that no token is ever implicitly valued at par:
     *         - `PEGGED` tokens are USD-pegged, with one whole token valued at 1 USD.
     *         - `VAULT` tokens are ERC4626 vaults with a USD-pegged underlying asset. The USD
     *           price of one whole share is its exchange rate (`convertToAssets`), with the asset
     *           valued at par, normalized to 1e18 precision.
     *         - `NONE` clears the configuration, which disables all actions (including
     *           decreasing) with the token.
     *         For vaults, the current USD price is recorded as the reference USD price. From then
     *         on, the USD price is required to be within:
     *
     *           [refUsdPrice, refUsdPrice * (1 + maxGrowthPerYear * elapsed / 365 days)]
     *
     *         where `elapsed` is the time since the reference was recorded. The reference only
     *         moves up, to the current USD price, every time the vault token is used to mint,
     *         increase or swap, so the width of the range is bounded by the time since the token
     *         was last used. As the growth allowance applies to the moved reference, it compounds,
     *         so the cumulative growth is bounded by `exp(maxGrowthPerYear)` per year rather than
     *         `1 + maxGrowthPerYear` (e.g. ~10.52% instead of 10%). A USD price below the
     *         reference is never accepted, and requires the token to be reconfigured.
     *         Only vaults with a non-decreasing exchange rate are supported.
     * @param  token            Address of the token.
     * @param  kind             How the token is valued in USD terms.
     * @param  maxGrowthPerYear Maximum relative growth of the USD price of a vault share per year
     *                          (1e18 = 100%). Must be non-zero and at most 1e18 for vault tokens,
     *                          and zero for non-vault tokens.
     */
    function setTokenConfig(address token, TokenKind kind, uint256 maxGrowthPerYear) external;

    /**
     * @notice Swaps tokens via the Uniswap V4 Universal Router (exact input). Reverts if the USD
     *         value of `amountOutMin` is below the USD value of `amountIn` scaled by the pool's
     *         swap max slippage.
     * @param  poolId       Uniswap V4 pool identifier.
     * @param  tokenIn      Address of the input token.
     * @param  amountIn     Amount of input tokens to swap.
     * @param  amountOutMin Minimum output tokens to receive.
     */
    function swap(bytes32 poolId, address tokenIn, uint128 amountIn, uint128 amountOutMin) external;

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Address of the Permit2 contract used for token approvals (immutable).
    function permit2() external view returns (address);

    /// @notice Address of the Uniswap V4 PositionManager contract (immutable).
    function positionManager() external view returns (address);

    /// @notice Address of the Uniswap V4 Universal Router contract (immutable).
    function router() external view returns (address);

    /**********************************************************************************************/
    /*** View/Pure Functions                                                                    ***/
    /**********************************************************************************************/

    /**
     * @notice Returns the derived deposit rate limit key for a pool.
     * @param  poolId Uniswap V4 pool identifier.
     * @return key    Derived rate limit key.
     */
    function getAggregateDepositRateLimitKey(bytes32 poolId) external pure returns (bytes32 key);

    /**
     * @notice Returns the derived deposit rate limit key for a pool and token.
     * @param  poolId Uniswap V4 pool identifier.
     * @param  token  Address of the token being deposited.
     * @return key    Derived rate limit key.
     */
    function getAssetDepositRateLimitKey(bytes32 poolId, address token)
        external
        pure
        returns (bytes32 key);

    /**
     * @notice Returns the configured max slippage for a Uniswap V4 pool.
     * @param  poolId      Uniswap V4 pool identifier.
     * @return maxSlippage Max slippage in 1e18 precision. Zero means not set.
     */
    function getMaxSlippage(bytes32 poolId) external view returns (uint256 maxSlippage);

    /**
     * @notice Returns the configured swap max slippage for a Uniswap V4 pool.
     * @param  poolId          Uniswap V4 pool identifier.
     * @return swapMaxSlippage Swap max slippage in 1e18 precision. Zero means not set.
     */
    function getSwapMaxSlippage(bytes32 poolId) external view returns (uint256 swapMaxSlippage);

    /**
     * @notice Returns the derived swap rate limit key for a pool and token.
     * @param  poolId Uniswap V4 pool identifier.
     * @param  token  Address of the token being swapped.
     * @return key    Derived rate limit key.
     */
    function getSwapRateLimitKey(bytes32 poolId, address token) external pure returns (bytes32 key);

    /**
     * @notice Returns the configured tick limits for a Uniswap V4 pool.
     * @param  poolId               Uniswap V4 pool identifier.
     * @return tickLowerMinUsdPrice Minimum allowed USD price (1e18 precision) at the lower tick.
     * @return tickUpperMaxUsdPrice Maximum allowed USD price (1e18 precision) at the upper tick.
     * @return maxTickSpacing       Maximum allowed tick spacing.
     */
    function getTickLimits(bytes32 poolId)
        external
        view
        returns (uint256 tickLowerMinUsdPrice, uint256 tickUpperMaxUsdPrice, uint24 maxTickSpacing);

    /**
     * @notice Returns the configuration of a token.
     * @param  token            Address of the token.
     * @return kind             How the token is valued in USD terms.
     * @return asset            Underlying asset of the vault (zero address for non-vault tokens).
     * @return refUsdPrice      Reference USD price of one whole share (1e18 precision).
     * @return refTimestamp     Timestamp at which the reference USD price was recorded.
     * @return maxGrowthPerYear Maximum relative growth of the USD price per year (1e18 = 100%).
     */
    function getTokenConfig(address token)
        external
        view
        returns (
            TokenKind kind,
            address   asset,
            uint256   refUsdPrice,
            uint256   refTimestamp,
            uint256   maxGrowthPerYear
        );

    /**
     * @notice Returns the currently allowed USD price range of one whole vault share.
     * @dev    Returns zeros for tokens that are not configured as vaults.
     * @param  token       Address of the ERC4626 vault (share token).
     * @return minUsdPrice Minimum allowed USD price of one whole share (1e18 precision).
     * @return maxUsdPrice Maximum allowed USD price of one whole share (1e18 precision).
     */
    function getUsdPriceLimits(address token)
        external
        view
        returns (uint256 minUsdPrice, uint256 maxUsdPrice);

    /**
     * @notice Returns the derived aggregate withdraw rate limit key for a pool.
     * @param  poolId Uniswap V4 pool identifier.
     * @return key    Derived rate limit key.
     */
    function getAggregateWithdrawRateLimitKey(bytes32 poolId) external pure returns (bytes32 key);

    /**
     * @notice Returns the derived withdraw rate limit key for a pool and token.
     * @param  poolId Uniswap V4 pool identifier.
     * @param  token  Address of the token being withdrawn.
     * @return key    Derived rate limit key.
     */
    function getAssetWithdrawRateLimitKey(bytes32 poolId, address token)
        external
        pure
        returns (bytes32 key);

}
