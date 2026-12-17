// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Math } from "../../lib/openzeppelin-contracts/contracts/utils/math/Math.sol";

import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

import { Currency } from "../../lib/uniswap-v4-periphery/lib/v4-core/src/types/Currency.sol";
import { PoolKey }  from "../../lib/uniswap-v4-periphery/lib/v4-core/src/types/PoolKey.sol";
import { FullMath } from "../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/FullMath.sol";
import { TickMath } from "../../lib/uniswap-v4-periphery/lib/v4-core/src/libraries/TickMath.sol";
import { IHooks }   from "../../lib/uniswap-v4-periphery/lib/v4-core/src/interfaces/IHooks.sol";

import { Actions } from "../../lib/uniswap-v4-periphery/src/libraries/Actions.sol";

import { IUniswapV4Facet } from "../../src/facets/uniswap-v4/IUniswapV4Facet.sol";

import {
    IERC20Like,
    IPermit2Like,
    IPositionManagerLike,
    UniswapV4_TestBase
} from "./UniswapV4.t.sol";

interface IERC4626Like {

    function asset() external view returns (address);

    function convertToAssets(uint256 shares) external view returns (uint256 assets);

}

interface IPositionManagerPoolLike {

    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);

    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external;

}

/**
 * @dev Tests for the USD-denominated validations of the UniswapV4Facet, which allow it to support
 *      pools of USD-pegged tokens and/or ERC4626 vaults with USD-pegged underlying assets:
 *      - Tick limits expressed in underlying ticks when minting/increasing positions.
 *      - Token configs, required for every token, and the allowed USD price range of vault
 *        tokens bounding `convertToAssets`, which moves up as the vault accrues yield.
 *      - Aggregate deposit/withdraw rate limits charged in USD value.
 *      - Swap max slippage validated in USD value.
 */
abstract contract UniswapV4_UsdPrice_TestBase is UniswapV4_TestBase {

    // Max growth of the USD price of vault tokens, well above the yield of the tested vaults.
    uint256 internal constant _MAX_GROWTH_PER_YEAR = 0.2e18;

    // NOTE: Loose by default, so that the pool price check of mints and increases does not
    //       interfere with tests that move vault rates without moving the pool price.    
    uint256 internal constant _DEFAULT_MAX_SLIPPAGE = 0.5e18;

    // Tick limits are set to the USD prices at the underlying ticks `_fairUnderlyingTick -/+
    // _TICK_RANGE` (roughly 0.999 to 1.001 in USD terms).
    int24 internal constant _TICK_RANGE = 10;

    bytes32 internal _poolId;

    address internal _token0;
    address internal _token1;

    uint256 internal _unit0;
    uint256 internal _unit1;

    // Raw tick at which 1 USD of token0 is worth 1 USD of token1, at the time of the setup.
    int24 internal _fairTick;

    // Underlying tick at which 1 underlying asset0 is worth 1 underlying asset1 (i.e. the peg).
    int24 internal _fairUnderlyingTick;

    uint256 internal _tickLowerMinUsdPrice;
    uint256 internal _tickUpperMaxUsdPrice;

    // Liquidity amount that corresponds to roughly 100k USD of each token over a 20 tick range.
    uint128 internal _liquidity;

    mapping(address token => bool isVault) internal _isVault;

    // First vault token of the pool (if any), and the other token of the pool.
    address internal _vault;
    address internal _other;

    /**********************************************************************************************/
    /*** Setup helper functions                                                                 ***/
    /**********************************************************************************************/

    function _setUpTokens(address token0, bool isVault0, address token1, bool isVault1) internal {
        require(token0 < token1, "tokens-misordered");

        _token0 = token0;
        _token1 = token1;

        _unit0 = 10 ** IERC20Like(token0).decimals();
        _unit1 = 10 ** IERC20Like(token1).decimals();

        _isVault[token0] = isVault0;
        _isVault[token1] = isVault1;

        _vault = isVault0 ? token0 : token1;
        _other = isVault0 ? token1 : token0;

        _fairTick           = _getFairTick();
        _fairUnderlyingTick = _getFairUnderlyingTick();
        _liquidity          = uint128(2e7 * Math.sqrt(_unit0 * _unit1));
    }

    function _setUpExistingPool(bytes32 poolId) internal {
        _poolId = poolId;

        _setUpKeysAndLimits();
    }

    // Creates a new pool at the fair price and seeds it with roughly 1m USD of each token.
    function _setUpNewPool() internal {
        PoolKey memory poolKey = PoolKey({
            currency0   : Currency.wrap(_token0),
            currency1   : Currency.wrap(_token1),
            fee         : 100,
            tickSpacing : 1,
            hooks       : IHooks(address(0))
        });

        _poolId = keccak256(abi.encode(poolKey));

        IPositionManagerPoolLike(_UNISWAP_V4_POSITION_MANAGER).initializePool(
            poolKey,
            _getFairSqrtPriceX96()
        );

        deal(_token0, _user, 10_000_000 * _unit0);
        deal(_token1, _user, 10_000_000 * _unit1);

        bytes memory actions = abi.encodePacked(
            uint8(Actions.MINT_POSITION),
            uint8(Actions.SETTLE_PAIR)
        );

        bytes[] memory params = new bytes[](2);

        params[0] = abi.encode(
            poolKey,
            _fairTick - 100,
            _fairTick + 100,
            uint256(_liquidity) * 10,
            type(uint128).max,
            type(uint128).max,
            _user,
            ""
        );

        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);

        vm.startPrank(_user);

        IERC20Like(_token0).approve(_PERMIT2, type(uint256).max);
        IERC20Like(_token1).approve(_PERMIT2, type(uint256).max);

        IPermit2Like(_PERMIT2).approve(_token0, _UNISWAP_V4_POSITION_MANAGER, type(uint160).max, type(uint48).max);
        IPermit2Like(_PERMIT2).approve(_token1, _UNISWAP_V4_POSITION_MANAGER, type(uint160).max, type(uint48).max);

        IPositionManagerPoolLike(_UNISWAP_V4_POSITION_MANAGER).modifyLiquidities(
            abi.encode(actions, params),
            block.timestamp
        );

        vm.stopPrank();

        _setUpKeysAndLimits();
    }

    function _setUpKeysAndLimits() internal {
        _aggregateDepositLimitKey  = mainnetController.uniswapV4_getAggregateDepositRateLimitKey(_poolId);
        _token0DepositLimitKey     = mainnetController.uniswapV4_getAssetDepositRateLimitKey(_poolId, _token0);
        _token1DepositLimitKey     = mainnetController.uniswapV4_getAssetDepositRateLimitKey(_poolId, _token1);
        _aggregateWithdrawLimitKey = mainnetController.uniswapV4_getAggregateWithdrawRateLimitKey(_poolId);
        _token0WithdrawLimitKey    = mainnetController.uniswapV4_getAssetWithdrawRateLimitKey(_poolId, _token0);
        _token1WithdrawLimitKey    = mainnetController.uniswapV4_getAssetWithdrawRateLimitKey(_poolId, _token1);
        _token0SwapLimitKey        = mainnetController.uniswapV4_getSwapRateLimitKey(_poolId, _token0);
        _token1SwapLimitKey        = mainnetController.uniswapV4_getSwapRateLimitKey(_poolId, _token1);

        vm.startPrank(SPARK_PROXY);

        rateLimits.setRateLimitData(_aggregateDepositLimitKey,  100_000_000e18,        0);
        rateLimits.setRateLimitData(_token0DepositLimitKey,     100_000_000 * _unit0,  0);
        rateLimits.setRateLimitData(_token1DepositLimitKey,     100_000_000 * _unit1,  0);
        rateLimits.setRateLimitData(_aggregateWithdrawLimitKey, 100_000_000e18,        0);
        rateLimits.setRateLimitData(_token0WithdrawLimitKey,    100_000_000 * _unit0,  0);
        rateLimits.setRateLimitData(_token1WithdrawLimitKey,    100_000_000 * _unit1,  0);
        rateLimits.setRateLimitData(_token0SwapLimitKey,        100_000_000 * _unit0,  0);
        rateLimits.setRateLimitData(_token1SwapLimitKey,        100_000_000 * _unit1,  0);

        vm.stopPrank();

        _setDefaultTokenConfig(_token0);
        _setDefaultTokenConfig(_token1);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE);

        _setMaxSlippage(_DEFAULT_MAX_SLIPPAGE);
        _setSwapMaxSlippage(_DEFAULT_MAX_SLIPPAGE);

        deal(_token0, address(almProxy), 10_000_000 * _unit0);
        deal(_token1, address(almProxy), 10_000_000 * _unit1);
    }

    /**********************************************************************************************/
    /*** USD value helper functions                                                             ***/
    /**********************************************************************************************/

    // USD value of `amount` of `token` (1e18 precision), at the USD price of one whole `token`
    // (same as in the facet).
    function _getUsdValue(address token, uint256 amount) internal view returns (uint256) {
        return FullMath.mulDiv(amount, _getUsdPrice(token), 10 ** IERC20Like(token).decimals());
    }

    function _getAssetUnit(address token) internal view returns (uint256) {
        return 10 ** IERC20Like(_isVault[token] ? IERC4626Like(token).asset() : token).decimals();
    }

    function _getPriceX96AtTick(int24 tick, bool roundUp) internal pure returns (uint256) {
        uint256 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);

        return roundUp
            ? FullMath.mulDivRoundingUp(sqrtPriceX96, sqrtPriceX96, 1 << 96)
            : FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 96);
    }

    // Ratio by which raw prices are scaled into USD prices, i.e. the ratio of the USD values of
    // one base unit of each token (same as in the facet).
    function _getUsdRatio() internal view returns (uint256 numerator, uint256 denominator) {
        numerator   = _getUsdPrice(_token1) * _unit0;
        denominator = _getUsdPrice(_token0) * _unit1;
    }

    // USD price (1e18 precision) at a raw `tick`, rounded the same way as in the facet.
    function _getUsdPriceAtRawTick(int24 tick, bool roundUp) internal view returns (uint256) {
        ( uint256 numerator, uint256 denominator ) = _getUsdRatio();

        if (!roundUp) {
            return FullMath.mulDiv(
                FullMath.mulDiv(_getPriceX96AtTick(tick, false), numerator, denominator),
                1e18,
                1 << 96
            );
        }

        return FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(_getPriceX96AtTick(tick, true), numerator, denominator),
            1e18,
            1 << 96
        );
    }

    // Current USD price (1e18 precision) of the pool, rounded the same way as in the facet.
    function _getPoolUsdPrice(bool roundUp) internal view returns (uint256) {
        uint256 sqrtPriceX96 = _getCurrentSqrtPriceX96(_poolId);

        ( uint256 numerator, uint256 denominator ) = _getUsdRatio();

        if (!roundUp) {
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

    // Swaps `tokenIn` into the pool from an external account, until the USD price of the pool is
    // on the respective side of the peg (below it for token0, above it for token1).
    function _pushPoolUsdPrice(address tokenIn) internal {
        // NOTE: A separate account is used, as `_user` already has a USDT allowance set, which
        //       can not be overwritten with another non-zero allowance.
        address swapper = makeAddr("swapper");

        bool    zeroForOne = tokenIn == _token0;
        uint128 amountIn   = uint128(1_000 * (zeroForOne ? _unit0 : _unit1));

        for (uint256 i = 0; i < 100; ++i) {
            _externalSwap(_poolId, swapper, tokenIn, amountIn);

            if (zeroForOne ? _getPoolUsdPrice(true) < 1e18 : _getPoolUsdPrice(false) > 1e18) return;
        }

        revert("pool-usd-price-not-pushed");
    }

    // USD price (1e18 precision) at an underlying tick, i.e. a tick of the equivalent pool between
    // the underlying assets of the tokens, which only depends on the decimals of the assets.
    function _getUsdPriceAtUnderlyingTick(int24 tick, bool roundUp) internal view returns (uint256) {
        uint256 assetUnit0 = _getAssetUnit(_token0);
        uint256 assetUnit1 = _getAssetUnit(_token1);

        if (!roundUp) {
            return FullMath.mulDiv(
                FullMath.mulDiv(_getPriceX96AtTick(tick, false), assetUnit0, assetUnit1),
                1e18,
                1 << 96
            );
        }

        return FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(_getPriceX96AtTick(tick, true), assetUnit0, assetUnit1),
            1e18,
            1 << 96
        );
    }

    function _isValidTickLower(int24 tick) internal view returns (bool) {
        return _getUsdPriceAtRawTick(tick, false) >= _tickLowerMinUsdPrice;
    }

    function _isValidTickUpper(int24 tick) internal view returns (bool) {
        return _getUsdPriceAtRawTick(tick, true) <= _tickUpperMaxUsdPrice;
    }

    // Lowest raw tick that satisfies `_tickLowerMinUsdPrice`.
    function _getLowestValidTickLower() internal view returns (int24 tick) {
        tick = _getFairTick();

        while (_isValidTickLower(tick))  --tick;
        while (!_isValidTickLower(tick)) ++tick;
    }

    // Highest raw tick that satisfies `_tickUpperMaxUsdPrice`.
    function _getHighestValidTickUpper() internal view returns (int24 tick) {
        tick = _getFairTick();

        while (_isValidTickUpper(tick))  ++tick;
        while (!_isValidTickUpper(tick)) --tick;
    }

    // Underlying tick at which 1 whole asset0 is worth 1 whole asset1.
    function _getFairUnderlyingTick() internal view returns (int24) {
        return TickMath.getTickAtSqrtPrice(
            uint160(Math.sqrt(FullMath.mulDiv(_getAssetUnit(_token1), 1 << 192, _getAssetUnit(_token0))))
        );
    }

    // Raw sqrt price at which 1 USD of token0 is worth 1 USD of token1.
    function _getFairSqrtPriceX96() internal view returns (uint160) {
        return uint160(
            Math.sqrt(
                FullMath.mulDiv(
                    _getUsdValue(_token0, _unit0) * _unit1,
                    1 << 192,
                    _getUsdValue(_token1, _unit1) * _unit0
                )
            )
        );
    }

    function _getFairTick() internal view returns (int24) {
        return TickMath.getTickAtSqrtPrice(_getFairSqrtPriceX96());
    }

    // Lowest `amountOutMin` that satisfies the max slippage check for a swap of `amountIn`.
    function _getLowestAmountOutMin(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 maxSlippage
    )
        internal
        view
        returns (uint128)
    {
        uint256 usdValueIn = _getUsdValue(tokenIn, amountIn);

        // Binary search, as the USD value is monotonic in the amount.
        uint256 low  = 0;
        uint256 high = type(uint128).max;

        while (low < high) {
            uint256 mid = (low + high) / 2;

            if (_getUsdValue(tokenOut, mid) * 1e18 >= usdValueIn * maxSlippage) high = mid;
            else low = mid + 1;
        }

        return uint128(low);
    }

    /**********************************************************************************************/
    /*** Action helper functions                                                                ***/
    /**********************************************************************************************/

    function _mint(int24 tickLower, int24 tickUpper) internal returns (uint256 tokenId) {
        vm.prank(allocator);
        mainnetController.uniswapV4_mintPosition({
            poolId     : _poolId,
            tickLower  : tickLower,
            tickUpper  : tickUpper,
            liquidity  : _liquidity,
            amount0Max : uint128(10_000_000 * _unit0),
            amount1Max : uint128(10_000_000 * _unit1)
        });

        return IPositionManagerLike(_UNISWAP_V4_POSITION_MANAGER).nextTokenId() - 1;
    }

    function _increase(uint256 tokenId) internal {
        vm.prank(allocator);
        mainnetController.uniswapV4_increasePosition({
            poolId            : _poolId,
            tokenId           : tokenId,
            liquidityIncrease : _liquidity,
            amount0Max        : uint128(10_000_000 * _unit0),
            amount1Max        : uint128(10_000_000 * _unit1)
        });
    }

    // Sets the tick limits to the USD prices at the underlying ticks `tickLowerMin` and
    // `tickUpperMax`.
    function _setTickLimits(int24 tickLowerMin, int24 tickUpperMax) internal {
        _tickLowerMinUsdPrice = _getUsdPriceAtUnderlyingTick(tickLowerMin, false);
        _tickUpperMaxUsdPrice = _getUsdPriceAtUnderlyingTick(tickUpperMax, true);

        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setTickLimits({
            poolId               : _poolId,
            tickLowerMinUsdPrice : _tickLowerMinUsdPrice,
            tickUpperMaxUsdPrice : _tickUpperMaxUsdPrice,
            maxTickSpacing       : 100
        });
    }

    function _setTokenConfig(address token, IUniswapV4Facet.TokenKind kind, uint256 maxGrowthPerYear)
        internal
    {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setTokenConfig(token, uint8(kind), maxGrowthPerYear);
    }

    // Configures vault tokens as `VAULT` with the default max growth, and others as `PEGGED`.
    function _setDefaultTokenConfig(address token) internal {
        if (_isVault[token]) {
            _setTokenConfig(token, IUniswapV4Facet.TokenKind.VAULT, _MAX_GROWTH_PER_YEAR);
        } else {
            _setTokenConfig(token, IUniswapV4Facet.TokenKind.PEGGED, 0);
        }
    }

    function _setMaxSlippage(uint256 maxSlippage) internal {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setMaxSlippage(_poolId, maxSlippage);
    }

    function _setSwapMaxSlippage(uint256 swapMaxSlippage) internal {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setSwapMaxSlippage(_poolId, swapMaxSlippage);
    }

    function _getRefUsdPrice(address token) internal view returns (uint256 refUsdPrice) {
        ( , , refUsdPrice, , ) = mainnetController.uniswapV4_getTokenConfig(token);
    }

    function _getRefTimestamp(address token) internal view returns (uint256 refTimestamp) {
        ( , , , refTimestamp, ) = mainnetController.uniswapV4_getTokenConfig(token);
    }

    // USD value of one whole `token` (1e18 precision), at the exchange rate reported by the vault.
    // NOTE: Vaults are sampled from 1e18 whole shares, the same way as in the facet, so that the
    //       USD price has full 1e18 precision regardless of the decimals of the asset.
    function _getUsdPrice(address token) internal view returns (uint256) {
        if (!_isVault[token]) return 1e18;

        return
            IERC4626Like(token).convertToAssets(10 ** IERC20Like(token).decimals() * 1e18) /
            _getAssetUnit(token);
    }

    // Expects mint, increase and swaps in both directions to revert with `reason`.
    function _assertAddingExposureReverts(
        uint256        tokenId,
        int24          tickLower,
        int24          tickUpper,
        bytes   memory reason
    )
        internal
    {
        vm.expectRevert(reason);
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert(reason);
        this.externalIncrease(tokenId);

        vm.expectRevert(reason);
        this.externalSwap(_token0, uint128(1_000 * _unit0), 0);

        vm.expectRevert(reason);
        this.externalSwap(_token1, uint128(1_000 * _unit1), 0);
    }

    // Decreases `_liquidity` of the position, and asserts that the aggregate withdraw rate limit
    // is charged with the USD prices (of one whole token, 1e18 precision) of the tokens.
    function _assertDecreaseChargedAtUsdPrices(
        uint256 tokenId,
        uint256 usdPrice0,
        uint256 usdPrice1
    )
        internal
    {
        uint256 balance0 = IERC20Like(_token0).balanceOf(address(almProxy));
        uint256 balance1 = IERC20Like(_token1).balanceOf(address(almProxy));

        uint256 withdrawLimit = rateLimits.getCurrentRateLimit(_aggregateWithdrawLimitKey);

        vm.prank(allocator);
        mainnetController.uniswapV4_decreasePosition(_poolId, tokenId, _liquidity, 0, 0);

        uint256 amount0 = IERC20Like(_token0).balanceOf(address(almProxy)) - balance0;
        uint256 amount1 = IERC20Like(_token1).balanceOf(address(almProxy)) - balance1;

        // NOTE: Positions out of range of the current price only return one of the tokens.
        assertGt(amount0 + amount1, 0);

        assertApproxEqRel(
            withdrawLimit - rateLimits.getCurrentRateLimit(_aggregateWithdrawLimitKey),
            amount0 * usdPrice0 / _unit0 + amount1 * usdPrice1 / _unit1,
            1e12
        );
    }

    /**********************************************************************************************/
    /*** Underlying tick limit tests (all pools)                                                ***/
    /**********************************************************************************************/

    function test_uniswapV4_underlyingTickLimits_fairTick() external view {
        // Underlying tick limits around the peg translate into raw ticks around the fair tick
        // (within one tick of rounding), regardless of the decimals and the exchange rates.
        assertApproxEqAbs(_getLowestValidTickLower(),  _fairTick - _TICK_RANGE, 1);
        assertApproxEqAbs(_getHighestValidTickUpper(), _fairTick + _TICK_RANGE, 1);
    }

    function test_uniswapV4_mintPosition_underlyingTickBoundaries() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        vm.expectRevert("UniswapV4Facet/tickLower-usd-price-too-low");
        this.externalMint(tickLower - 1, tickUpper);

        vm.expectRevert("UniswapV4Facet/tickUpper-usd-price-too-high");
        this.externalMint(tickLower, tickUpper + 1);

        uint256 tokenId = _mint(tickLower, tickUpper);

        assertEq(
            IPositionManagerLike(_UNISWAP_V4_POSITION_MANAGER).ownerOf(tokenId),
            address(almProxy)
        );

        assertEq(
            IPositionManagerLike(_UNISWAP_V4_POSITION_MANAGER).getPositionLiquidity(tokenId),
            _liquidity
        );
    }

    function test_uniswapV4_increasePosition_underlyingTickBoundaries() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        // Position ticks are re-checked against the current limits on increase.
        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE + 1, _fairUnderlyingTick + _TICK_RANGE);

        vm.expectRevert("UniswapV4Facet/tickLower-usd-price-too-low");
        this.externalIncrease(tokenId);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE - 1);

        vm.expectRevert("UniswapV4Facet/tickUpper-usd-price-too-high");
        this.externalIncrease(tokenId);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE);

        _increase(tokenId);

        assertEq(
            IPositionManagerLike(_UNISWAP_V4_POSITION_MANAGER).getPositionLiquidity(tokenId),
            _liquidity * 2
        );
    }

    /**********************************************************************************************/
    /*** Pool price tests (all pools)                                                           ***/
    /**********************************************************************************************/

    function test_uniswapV4_poolPrice_maxSlippageRequired() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0);

        vm.expectRevert("UniswapV4Facet/max-slippage-not-set");
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert("UniswapV4Facet/max-slippage-not-set");
        this.externalIncrease(tokenId);

        // Decreasing is not subject to the pool price check.
        this.externalDecrease(tokenId);

        // Swapping is bound by the swap max slippage, which is set separately.
        uint128 amountIn = uint128(1_000 * _unit0);

        _swap(
            _poolId,
            _token0,
            amountIn,
            _getLowestAmountOutMin(_token0, _token1, amountIn, _DEFAULT_MAX_SLIPPAGE)
        );

        _setSwapMaxSlippage(0);

        vm.expectRevert("UniswapV4Facet/swap-max-slippage-not-set");
        this.externalSwap(_token0, amountIn, 1);
    }

    function test_uniswapV4_poolPrice_tooLowBoundary() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        // Token0 is sold into the pool, so that it is worth less than the peg in the pool.
        _pushPoolUsdPrice(_token0);

        uint256 poolUsdPrice = _getPoolUsdPrice(false);

        assertLt(poolUsdPrice, 1e18);

        _setMaxSlippage(poolUsdPrice + 1);

        vm.expectRevert("UniswapV4Facet/pool-usd-price-too-low");
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert("UniswapV4Facet/pool-usd-price-too-low");
        this.externalIncrease(tokenId);

        _setMaxSlippage(poolUsdPrice);

        _mint(tickLower, tickUpper);
        _increase(tokenId);
    }

    function test_uniswapV4_poolPrice_tooHighBoundary() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        // Token1 is sold into the pool, so that token0 is worth more than the peg in the pool.
        _pushPoolUsdPrice(_token1);

        uint256 poolUsdPrice = _getPoolUsdPrice(true);

        assertGt(poolUsdPrice, 1e18);

        // Highest max slippage for which `poolUsdPrice <= 1e36 / maxSlippage`.
        uint256 maxSlippage = 1e36 / poolUsdPrice;

        _setMaxSlippage(maxSlippage + 1);

        vm.expectRevert("UniswapV4Facet/pool-usd-price-too-high");
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert("UniswapV4Facet/pool-usd-price-too-high");
        this.externalIncrease(tokenId);

        _setMaxSlippage(maxSlippage);

        _mint(tickLower, tickUpper);
        _increase(tokenId);
    }

    /**********************************************************************************************/
    /*** Token config tests (all pools)                                                         ***/
    /**********************************************************************************************/

    function test_uniswapV4_tokenConfigRequired() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        // Without a config, no token is implicitly valued at par, and all actions (including
        // decreasing) revert, regardless of which token of the pool is not configured.
        _setTokenConfig(_token0, IUniswapV4Facet.TokenKind.NONE, 0);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "UniswapV4Facet/token-not-configured");

        vm.expectRevert("UniswapV4Facet/token-not-configured");
        this.externalDecrease(tokenId);

        _setDefaultTokenConfig(_token0);
        _setTokenConfig(_token1, IUniswapV4Facet.TokenKind.NONE, 0);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "UniswapV4Facet/token-not-configured");

        vm.expectRevert("UniswapV4Facet/token-not-configured");
        this.externalDecrease(tokenId);

        _setDefaultTokenConfig(_token1);

        _increase(tokenId);

        this.externalDecrease(tokenId);
    }

    // NOTE: External wrappers so that `vm.expectRevert` applies to the controller call and not to
    //       the view calls made by the helpers.
    function externalMint(int24 tickLower, int24 tickUpper) external {
        _mint(tickLower, tickUpper);
    }

    function externalIncrease(uint256 tokenId) external {
        _increase(tokenId);
    }

    function externalDecrease(uint256 tokenId) external {
        vm.prank(allocator);
        mainnetController.uniswapV4_decreasePosition(_poolId, tokenId, _liquidity, 0, 0);
    }

    function externalSwap(address tokenIn, uint128 amountIn, uint128 amountOutMin) external {
        vm.prank(allocator);
        mainnetController.uniswapV4_swap(_poolId, tokenIn, amountIn, amountOutMin);
    }

}

/**
 * @dev Tests that only apply to pools where at least one token is an ERC4626 vault.
 */
abstract contract UniswapV4_YieldBearing_Tests is UniswapV4_UsdPrice_TestBase {

    /**********************************************************************************************/
    /*** Aggregate rate limit tests                                                             ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_aggregateRateLimitsInUsdValue() external {
        uint256 balance0 = IERC20Like(_token0).balanceOf(address(almProxy));
        uint256 balance1 = IERC20Like(_token1).balanceOf(address(almProxy));

        uint256 tokenId = _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        uint256 amount0 = balance0 - IERC20Like(_token0).balanceOf(address(almProxy));
        uint256 amount1 = balance1 - IERC20Like(_token1).balanceOf(address(almProxy));

        assertGt(amount0, 0);
        assertGt(amount1, 0);

        uint256 usdValue = _getUsdValue(_token0, amount0) + _getUsdValue(_token1, amount1);

        // Vault shares are valued at more than 1 USD each.
        assertGt(
            usdValue,
            _toNormalizedAmount(_token0, amount0) + _toNormalizedAmount(_token1, amount1)
        );

        // Aggregate rate limit is charged in USD value (up to the rounding of `convertToAssets`),
        // per-asset rate limits are charged in token amounts.
        assertApproxEqAbs(
            100_000_000e18 - rateLimits.getCurrentRateLimit(_aggregateDepositLimitKey),
            usdValue,
            2e12
        );

        assertEq(100_000_000 * _unit0 - rateLimits.getCurrentRateLimit(_token0DepositLimitKey), amount0);
        assertEq(100_000_000 * _unit1 - rateLimits.getCurrentRateLimit(_token1DepositLimitKey), amount1);

        balance0 = IERC20Like(_token0).balanceOf(address(almProxy));
        balance1 = IERC20Like(_token1).balanceOf(address(almProxy));

        vm.prank(allocator);
        mainnetController.uniswapV4_decreasePosition(_poolId, tokenId, _liquidity, 0, 0);

        amount0 = IERC20Like(_token0).balanceOf(address(almProxy)) - balance0;
        amount1 = IERC20Like(_token1).balanceOf(address(almProxy)) - balance1;

        assertGt(amount0, 0);
        assertGt(amount1, 0);

        assertApproxEqAbs(
            100_000_000e18 - rateLimits.getCurrentRateLimit(_aggregateWithdrawLimitKey),
            _getUsdValue(_token0, amount0) + _getUsdValue(_token1, amount1),
            2e12
        );

        assertEq(100_000_000 * _unit0 - rateLimits.getCurrentRateLimit(_token0WithdrawLimitKey), amount0);
        assertEq(100_000_000 * _unit1 - rateLimits.getCurrentRateLimit(_token1WithdrawLimitKey), amount1);
    }

    /**********************************************************************************************/
    /*** Vault config tests                                                                     ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_vaultCanNotBeConfiguredAsPegged() external {
        vm.expectRevert("UniswapV4Facet/token-is-vault");
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setTokenConfig(_vault, uint8(IUniswapV4Facet.TokenKind.PEGGED), 0);
    }

    function test_uniswapV4_yieldBearing_setTokenConfigRecordsUsdPrice() external {
        skip(1 days);

        _setTokenConfig(_vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        (
            uint8   kind,
            address asset,
            uint256 refUsdPrice,
            uint256 refTimestamp,
            uint256 maxGrowthPerYear
        ) = mainnetController.uniswapV4_getTokenConfig(_vault);

        assertEq(kind,             uint8(IUniswapV4Facet.TokenKind.VAULT));
        assertEq(asset,            IERC4626Like(_vault).asset());
        assertEq(refUsdPrice,      _getUsdPrice(_vault));
        assertEq(refTimestamp,     block.timestamp);
        assertEq(maxGrowthPerYear, 0.1e18);

        // The USD price of a whole share is above 1 USD, as the vault has accrued yield.
        assertGt(refUsdPrice, 1e18);
    }

    /**********************************************************************************************/
    /*** Reference USD price tests                                                              ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_refUsdPriceMovesUpOnMint() external {
        uint256 refUsdPrice = _getRefUsdPrice(_vault);

        skip(1 days);

        uint256 usdPrice = _getUsdPrice(_vault);

        // The vault has accrued yield.
        assertGt(usdPrice, refUsdPrice);

        vm.expectEmit(address(mainnetController));
        emit IUniswapV4Facet.UniswapV4RefUsdPriceUpdated(_vault, usdPrice);

        // NOTE: Ticks away from the boundaries, so that the position remains valid as yield accrues.
        uint256 tokenId = _mint(
            _getLowestValidTickLower()  + _TICK_RANGE / 2,
            _getHighestValidTickUpper() - _TICK_RANGE / 2
        );

        assertEq(_getRefUsdPrice(_vault),  usdPrice);
        assertEq(_getRefTimestamp(_vault), block.timestamp);

        // The allowed USD price range is narrowed down to the current USD price.
        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = mainnetController.uniswapV4_getUsdPriceLimits(_vault);

        assertEq(minUsdPrice, usdPrice);
        assertEq(maxUsdPrice, usdPrice);

        // Decreasing does not move the reference USD price.
        skip(1 days);

        vm.prank(allocator);
        mainnetController.uniswapV4_decreasePosition(_poolId, tokenId, _liquidity, 0, 0);

        assertEq(_getRefUsdPrice(_vault),  usdPrice);
        assertEq(_getRefTimestamp(_vault), block.timestamp - 1 days);

        // Increasing does.
        _increase(tokenId);

        assertEq(_getRefUsdPrice(_vault),  _getUsdPrice(_vault));
        assertEq(_getRefTimestamp(_vault), block.timestamp);
    }

    function test_uniswapV4_yieldBearing_refUsdPriceMovesUpOnSwap() external {
        _setSwapMaxSlippage(0.99e18);

        skip(1 days);

        uint256 usdPrice = _getUsdPrice(_vault);

        assertGt(usdPrice, _getRefUsdPrice(_vault));

        uint128 amountIn = uint128(1_000 * _unit1);

        _swap(_poolId, _token1, amountIn, _getLowestAmountOutMin(_token1, _token0, amountIn, 0.99e18));

        assertEq(_getRefUsdPrice(_vault),  usdPrice);
        assertEq(_getRefTimestamp(_vault), block.timestamp);
    }

    function test_uniswapV4_yieldBearing_refUsdPriceUnchangedWithoutYield() external {
        uint256 refUsdPrice  = _getRefUsdPrice(_vault);
        uint256 refTimestamp = _getRefTimestamp(_vault);

        skip(1 days);

        // The exchange rate did not change, so the growth allowance keeps accumulating.
        _mockUsdPrice(_vault, refUsdPrice);

        assertEq(_getUsdPrice(_vault), refUsdPrice);

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        assertEq(_getRefUsdPrice(_vault),  refUsdPrice);
        assertEq(_getRefTimestamp(_vault), refTimestamp);
    }

    /**********************************************************************************************/
    /*** Allowed USD price range tests                                                          ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_usdPriceBelowRef() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        uint256 refUsdPrice = _getRefUsdPrice(_vault);

        skip(1 days);

        // The exchange rate drops just below the reference USD price, which is never accepted.
        _mockUsdPrice(_vault, refUsdPrice - 1);

        assertLt(_getUsdPrice(_vault), refUsdPrice);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "UniswapV4Facet/usd-price-out-of-bounds");

        // Withdrawals and are charged at the reference USD price and only blocked when TokenConfig isn't set
        _assertDecreaseChargedAtUsdPrices(tokenId, _getClampedUsdPrice(_token0), _getClampedUsdPrice(_token1));

        assertEq(_getClampedUsdPrice(_vault), refUsdPrice);

        // Reconfiguring the vault accepts the lower USD price.
        _setDefaultTokenConfig(_vault);
        _setDefaultTokenConfig(_other);

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());
    }

    function test_uniswapV4_yieldBearing_usdPriceAboveMax() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        skip(1 days);

        ( , uint256 maxUsdPrice ) = mainnetController.uniswapV4_getUsdPriceLimits(_vault);

        // The allowed USD price range has grown by `_MAX_GROWTH_PER_YEAR` over one day.
        uint256 refUsdPrice = _getRefUsdPrice(_vault);

        assertEq(maxUsdPrice, refUsdPrice + refUsdPrice * _MAX_GROWTH_PER_YEAR * 1 days / (1e18 * 365 days));

        // Boundary is inclusive.
        _mockUsdPrice(_vault, maxUsdPrice);

        assertLe(_getUsdPrice(_vault), maxUsdPrice);

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        assertEq(_getRefUsdPrice(_vault), _getUsdPrice(_vault));

        // Above the max USD price, all actions adding exposure revert.
        skip(1 days);

        ( , maxUsdPrice ) = mainnetController.uniswapV4_getUsdPriceLimits(_vault);

        _mockUsdPrice(_vault, maxUsdPrice + 1e12);

        assertGt(_getUsdPrice(_vault), maxUsdPrice);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "UniswapV4Facet/usd-price-out-of-bounds");

        // Withdrawals and are charged at the reference USD price and only blocked when TokenConfig isn't set
        assertEq(_getClampedUsdPrice(_vault), maxUsdPrice);

        _assertDecreaseChargedAtUsdPrices(tokenId, _getClampedUsdPrice(_token0), _getClampedUsdPrice(_token1));
    }

    function test_uniswapV4_yieldBearing_convertToAssetsReverts() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        // Expected USD prices on withdrawal, i.e. the reference USD price for vaults.
        uint256 usdPrice0 = _isVault[_token0] ? _getRefUsdPrice(_token0) : 1e18;
        uint256 usdPrice1 = _isVault[_token1] ? _getRefUsdPrice(_token1) : 1e18;

        vm.mockCallRevert(_vault, abi.encodeWithSelector(IERC4626Like.convertToAssets.selector), "");

        vm.expectRevert();
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert();
        this.externalIncrease(tokenId);

        vm.expectRevert();
        this.externalSwap(_token1, uint128(1_000 * _unit1), 0);

        // Withdrawals and are charged at the reference USD price and only blocked when TokenConfig isn't set
        _assertDecreaseChargedAtUsdPrices(tokenId, usdPrice0, usdPrice1);
    }

    function test_uniswapV4_yieldBearing_manipulatedRateRejected() external {
        ( uint256 numeratorBefore, uint256 denominatorBefore ) = _getUsdRatio();

        // The vault rate is manipulated to double.
        _mockUsdPrice(_vault, _getUsdPrice(_vault) * 2);

        // NOTE: The manipulation can also affect the rate of the other token (e.g. sUSDC is priced
        //       via sUSDS), so the expected shift of the valid raw tick range is derived from the
        //       change of the ratio of the USD prices: ~6931 ticks if only one token is
        //       affected, ~0 if both are affected equally.
        ( uint256 numeratorAfter, uint256 denominatorAfter ) = _getUsdRatio();

        int24 expectedShift = TickMath.getTickAtSqrtPrice(
            uint160(
                Math.sqrt(
                    FullMath.mulDiv(
                        numeratorBefore * denominatorAfter,
                        1 << 192,
                        denominatorBefore * numeratorAfter
                    )
                )
            )
        );

        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        assertApproxEqAbs(tickLower, _fairTick + expectedShift - _TICK_RANGE, 2);
        assertApproxEqAbs(tickUpper, _fairTick + expectedShift + _TICK_RANGE, 2);

        // The manipulated USD price is outside of the allowed range, so all actions are rejected.
        vm.expectRevert("UniswapV4Facet/usd-price-out-of-bounds");
        this.externalMint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        uint128 amountIn = uint128(1_000 * 10 ** IERC20Like(_other).decimals());

        vm.expectRevert("UniswapV4Facet/usd-price-out-of-bounds");
        this.externalSwap(_other, amountIn, 0);

        // The position would have been accepted if the manipulated rate was configured.
        _setDefaultTokenConfig(_token0);
        _setDefaultTokenConfig(_token1);

        // NOTE: The pool price was not moved along with the rate, so it is up to 2x away from the
        //       peg in USD terms, which requires a looser max slippage to pass the pool price check.
        _setMaxSlippage(0.4e18);

        _mint(tickLower, tickUpper);
    }

    /**********************************************************************************************/
    /*** Vault helper functions                                                                 ***/
    /**********************************************************************************************/

    // Base units of the underlying asset that one whole share of `vault` is worth at `usdPrice`
    // (rounded down).
    function _getAssetsForUsdPrice(address vault, uint256 usdPrice) internal view returns (uint256) {
        return usdPrice * _getAssetUnit(vault) / 1e18;
    }

    // Mocks the exchange rate of one whole share of `vault` to be worth `usdPrice` (rounded down),
    // as well as the amount of shares used by the facet to sample the USD price (1e18 whole
    // shares), which is exact.
    function _mockUsdPrice(address vault, uint256 usdPrice) internal {
        uint256 unit = 10 ** IERC20Like(vault).decimals();

        vm.mockCall(
            vault,
            abi.encodeCall(IERC4626Like.convertToAssets, (unit)),
            abi.encode(_getAssetsForUsdPrice(vault, usdPrice))
        );

        vm.mockCall(
            vault,
            abi.encodeCall(IERC4626Like.convertToAssets, (unit * 1e18)),
            abi.encode(usdPrice * _getAssetUnit(vault))
        );
    }

    // USD price of one whole `token`, clamped to its allowed USD price range (as on withdrawal).
    function _getClampedUsdPrice(address token) internal view returns (uint256) {
        if (!_isVault[token]) return 1e18;

        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = mainnetController.uniswapV4_getUsdPriceLimits(token);

        uint256 usdPrice = _getUsdPrice(token);

        if (usdPrice < minUsdPrice) return minUsdPrice;
        if (usdPrice > maxUsdPrice) return maxUsdPrice;

        return usdPrice;
    }

    /**********************************************************************************************/
    /*** Swap max slippage tests                                                                ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_swap_token0ToToken1_maxSlippageInUsdValue() external {
        _test_swap_maxSlippageInUsdValue(_token0, _token1, 10_000 * _unit0);
    }

    function test_uniswapV4_yieldBearing_swap_token1ToToken0_maxSlippageInUsdValue() external {
        _test_swap_maxSlippageInUsdValue(_token1, _token0, 10_000 * _unit1);
    }

    function _test_swap_maxSlippageInUsdValue(address tokenIn, address tokenOut, uint256 amountIn)
        internal
    {
        _setSwapMaxSlippage(0.999e18);

        uint128 amountOutMin = _getLowestAmountOutMin(tokenIn, tokenOut, amountIn, 0.999e18);

        // The lowest valid `amountOutMin` is worth 99.9% of `amountIn` in USD terms...
        assertApproxEqRel(
            _getUsdValue(tokenOut, amountOutMin),
            _getUsdValue(tokenIn, amountIn) * 0.999e18 / 1e18,
            1e12
        );

        // ...which differs from 99.9% of `amountIn` in token terms, unless both tokens have the
        // same USD price (e.g. sUSDS and sUSDC, which share the exchange rate of sUSDS).
        if (_getUsdPrice(tokenIn) != _getUsdPrice(tokenOut)) {
            assertNotEq(
                _toNormalizedAmount(tokenOut, amountOutMin),
                _toNormalizedAmount(tokenIn, amountIn) * 0.999e18 / 1e18
            );
        }

        vm.expectRevert("UniswapV4Facet/amountOutMin-too-low");
        vm.prank(allocator);
        mainnetController.uniswapV4_swap(_poolId, tokenIn, uint128(amountIn), amountOutMin - 1);

        uint256 amountOut = _swap(_poolId, tokenIn, uint128(amountIn), amountOutMin);

        assertGe(amountOut, amountOutMin);
    }

}

/**************************************************************************************************/
/*** USD-pegged / USD-pegged (existing pool, 6 and 18 decimals)                                 ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_UsdPrice_USDT_USDS_Tests is UniswapV4_UsdPrice_TestBase {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.USDT, false, Ethereum.USDS, false);

        _setUpExistingPool(0xb54ece65cc2ddd3eaec0ad18657470fb043097220273d87368a062c7d4e59180);
    }

    function test_uniswapV4_usdPrice_decimals() external view {
        // Raw price of 1e12 USDS base units per USDT base unit is a USD price of 1, and underlying
        // ticks are raw ticks, as neither token is a vault.
        assertEq(_fairTick,           276_324);
        assertEq(_fairUnderlyingTick, 276_324);
    }

}

/**************************************************************************************************/
/*** ERC4626 / USD-pegged                                                                       ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_UsdPrice_SUSDS_USDT_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.SUSDS, true, Ethereum.USDT, false);

        _setUpNewPool();
    }

    function test_uniswapV4_mintPosition_underlyingTickLimitsTrackVaultRate() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        uint256 rate = IERC4626Like(Ethereum.SUSDS).convertToAssets(1e18);

        skip(365 days);

        // sUSDS has accrued yield, so the same raw ticks are now a lower USDT per USDS price.
        assertGt(IERC4626Like(Ethereum.SUSDS).convertToAssets(1e18), rate * 1.04e18 / 1e18);

        vm.expectRevert("UniswapV4Facet/tickLower-usd-price-too-low");
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert("UniswapV4Facet/tickLower-usd-price-too-low");
        this.externalIncrease(tokenId);

        // Without any governance action, the allowed raw tick range has moved with the rate.
        int24 newTickLower = _getLowestValidTickLower();
        int24 newTickUpper = _getHighestValidTickUpper();

        assertGt(newTickLower, tickLower + 390);
        assertGt(newTickUpper, tickUpper + 390);

        assertApproxEqAbs(newTickUpper - newTickLower, tickUpper - tickLower, 1);

        vm.expectRevert("UniswapV4Facet/tickLower-usd-price-too-low");
        this.externalMint(newTickLower - 1, newTickUpper);

        vm.expectRevert("UniswapV4Facet/tickUpper-usd-price-too-high");
        this.externalMint(newTickLower, newTickUpper + 1);

        _mint(newTickLower, newTickUpper);
    }

}

/**************************************************************************************************/
/*** ERC4626 / ERC4626 (underlying assets with 18 and 6 decimals)                               ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_UsdPrice_SUSDS_SUSDC_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.SUSDS, true, Ethereum.SUSDC, true);

        // NOTE: The exchange rate of sUSDC is derived from `sUSDS.convertToAssets(1e18)`, so
        //       mocking the rate of one whole sUSDS (as the tests do for `_vault`) would also move
        //       the rate of one whole sUSDC, but not the rate of other amounts of sUSDC.
        _vault = _token1;
        _other = _token0;

        _setUpNewPool();
    }

}

/**************************************************************************************************/
/*** USD-pegged / SparkVault V2 (6 decimal shares and asset)                                    ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_UsdPrice_USDT_SKYUSDT_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.USDT, false, Ethereum.SPARK_VAULT_V2_SPUSDT, true);

        _setUpNewPool();
    }

    function _getBlock() internal pure override returns (uint256) {
        return 23784439;  // November 12, 2025 (after the SparkVault V2 skyUSDT deployment)
    }

}

/**************************************************************************************************/
/*** ERC4626 / SparkVault V2 (underlying assets with 18 and 6 decimals)                         ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_UsdPrice_SUSDS_SKYUSDT_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.SUSDS, true, Ethereum.SPARK_VAULT_V2_SPUSDT, true);

        _setUpNewPool();
    }

    function _getBlock() internal pure override returns (uint256) {
        return 23784439;  // November 12, 2025 (after the SparkVault V2 skyUSDT deployment)
    }

}
