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
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    struct TickLimits {
        uint256 tickLowerMinPrice;  // Min price at the lower tick, relative to fair (1e18 = parity)
        uint256 tickUpperMaxPrice;  // Max price at the upper tick, relative to fair (1e18 = parity)
        uint24  maxTickSpacing;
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
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tickLowerMinPrice Minimum allowed price (1e18 = parity) at the lower tick.
     * @param  tickUpperMaxPrice Maximum allowed price (1e18 = parity) at the upper tick.
     * @param  maxTickSpacing    Maximum allowed tick spacing between lower and upper.
     */
    event UniswapV4TickLimitsSet(
        bytes32 indexed poolId,
        uint256         tickLowerMinPrice,
        uint256         tickUpperMaxPrice,
        uint24          maxTickSpacing
    );

    /**
     * @notice Emitted when the pricing module of a token is set.
     * @param  token  Address of the token.
     * @param  module Address of the pricing module (zero address if the token was unset).
     */
    event UniswapV4PricingModuleSet(address indexed token, address indexed module);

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
     * @notice Sets the max slippage for a Uniswap V4 pool.
     * @param  poolId      Uniswap V4 pool identifier.
     * @param  maxSlippage Max slippage in 1e18 precision (1e18 = no slippage).
     */
    function setMaxSlippage(bytes32 poolId, uint256 maxSlippage) external;

    /**
     * @notice Sets the pricing module of a token, used by all pools and swaps.
     * @dev    There is no fallback: a token without a pricing module can not be used to mint,
     *         increase or swap, nor to decrease a position. All tokens in a pool must have
     *         pricing modules with the same denomination and `scale()`, which is only partially
     *         enforced (`scale()` equality is checked when used).
     * @param  token  Address of the token.
     * @param  module Address of the pricing module, or the zero address to unset the token.
     */
    function setPricingModule(address token, address module) external;

    /**
     * @notice Sets the tick limits for liquidity positions on a pool.
     * @dev    `tickLowerMinPrice` and `tickUpperMaxPrice` are prices relative to the fair price
     *         of the pool, i.e. the price of token1 per 1 unit of token0 as implied by the prices
     *         of the pricing modules of the tokens (1e18 = parity, e.g. `0.99e18` and `1.01e18`
     *         for 1% around the fair price). The price at each tick of a position is converted
     *         to be relative to the fair price, so that the limits are independent of token
     *         decimals and do not need to be updated as, for example, a vault token accrues yield.
     *         `maxTickSpacing` is in raw pool ticks, which bounds the width of a position equally
     *         in relative terms, as the conversion scales all prices by the same factor.
     *         Pass all zeros to clear the limits, which disables minting and increasing positions.
     * @param  poolId            Uniswap V4 pool identifier.
     * @param  tickLowerMinPrice Minimum allowed price (1e18 = parity) at the lower tick.
     * @param  tickUpperMaxPrice Maximum allowed price (1e18 = parity) at the upper tick.
     * @param  maxTickSpacing    Maximum allowed tick spacing between bounds.
     */
    function setTickLimits(
        bytes32 poolId,
        uint256 tickLowerMinPrice,
        uint256 tickUpperMaxPrice,
        uint24  maxTickSpacing
    )
        external;

    /**
     * @notice Swaps tokens via the Uniswap V4 Universal Router (exact input).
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
     * @notice Returns the derived swap rate limit key for a pool and token.
     * @param  poolId Uniswap V4 pool identifier.
     * @param  token  Address of the token being swapped.
     * @return key    Derived rate limit key.
     */
    function getSwapRateLimitKey(bytes32 poolId, address token) external pure returns (bytes32 key);

    /**
     * @notice Returns the configured tick limits for a Uniswap V4 pool.
     * @param  poolId            Uniswap V4 pool identifier.
     * @return tickLowerMinPrice Minimum allowed price (1e18 = parity) at the lower tick.
     * @return tickUpperMaxPrice Maximum allowed price (1e18 = parity) at the upper tick.
     * @return maxTickSpacing    Maximum allowed tick spacing.
     */
    function getTickLimits(bytes32 poolId)
        external
        view
        returns (uint256 tickLowerMinPrice, uint256 tickUpperMaxPrice, uint24 maxTickSpacing);

    /**
     * @notice Returns the pricing module of a token.
     * @param  token  Address of the token.
     * @return module Address of the pricing module (zero address if not set).
     */
    function getPricingModule(address token) external view returns (address module);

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
