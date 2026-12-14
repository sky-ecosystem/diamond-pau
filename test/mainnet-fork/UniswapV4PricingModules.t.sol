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

import { BoundedVaultPricingModule } from "../../src/facets/uniswap-v4/pricing-modules/BoundedVaultPricingModule.sol";
import { IPricingModule }            from "../../src/facets/uniswap-v4/pricing-modules/IPricingModule.sol";
import { IVaultPricingModule }       from "../../src/facets/uniswap-v4/pricing-modules/IVaultPricingModule.sol";
import { StablePricingModule }       from "../../src/facets/uniswap-v4/pricing-modules/StablePricingModule.sol";
import { VaultPricingModule }        from "../../src/facets/uniswap-v4/pricing-modules/VaultPricingModule.sol";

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
 * @dev Tests for the pricing-module validations of the UniswapV4Facet, which allow it to support
 *      pools of pegged tokens and/or ERC4626 vaults over pegged underlying assets:
 *      - Tick limits expressed in underlying ticks when minting/increasing positions.
 *      - Pricing modules required for every token, with matching scales, and bounded vault
 *        exchange rates via `BoundedVaultPricingModule`.
 *      - Aggregate deposit/withdraw rate limits charged in module value units.
 *      - Swap max slippage validated in module value units.
 */
abstract contract UniswapV4_PricingModules_TestBase is UniswapV4_TestBase {

    // Scale of 1e36 ensures 18-decimal tokens and vaults over 18-decimal assets retain full
    // precision for per-base-unit prices (e.g. 1 USDS base unit = 1e18, 1 USDC base unit = 1e30).
    uint256 internal constant _SCALE = 1e36;

    // Max growth of the exchange rate of vault tokens, well above the yield of the tested vaults.
    uint256 internal constant _MAX_GROWTH_PER_YEAR = 0.2e18;

    // Tick limits are set to the relative prices at the underlying ticks `_fairUnderlyingTick -/+
    // _TICK_RANGE` (roughly 0.999 to 1.001 relative to the fair price).
    int24 internal constant _TICK_RANGE = 10;

    bytes32 internal _poolId;

    address internal _token0;
    address internal _token1;

    uint256 internal _unit0;
    uint256 internal _unit1;

    // Raw tick at which 1 value unit of token0 is worth 1 value unit of token1, at setup time.
    int24 internal _fairTick;

    // Underlying tick at which 1 underlying asset0 is worth 1 underlying asset1 (i.e. the peg).
    int24 internal _fairUnderlyingTick;

    uint256 internal _tickLowerMinPrice;
    uint256 internal _tickUpperMaxPrice;

    // Liquidity amount that corresponds to roughly 100k units of each token over a 20 tick range.
    uint128 internal _liquidity;

    mapping(address token => bool    isVault)            internal _isVault;
    mapping(address token => address pricingModule)      internal _pricingModules;
    mapping(address token => address assetPricingModule) internal _assetPricingModules;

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

    // Creates a new pool at the fair price and seeds it with roughly 1m units of each token.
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

        rateLimits.setRateLimitData(_aggregateDepositLimitKey,  100_000_000 * _SCALE, 0);
        rateLimits.setRateLimitData(_token0DepositLimitKey,     100_000_000 * _unit0, 0);
        rateLimits.setRateLimitData(_token1DepositLimitKey,     100_000_000 * _unit1, 0);
        rateLimits.setRateLimitData(_aggregateWithdrawLimitKey, 100_000_000 * _SCALE, 0);
        rateLimits.setRateLimitData(_token0WithdrawLimitKey,    100_000_000 * _unit0, 0);
        rateLimits.setRateLimitData(_token1WithdrawLimitKey,    100_000_000 * _unit1, 0);
        rateLimits.setRateLimitData(_token0SwapLimitKey,        100_000_000 * _unit0, 0);
        rateLimits.setRateLimitData(_token1SwapLimitKey,        100_000_000 * _unit1, 0);

        vm.stopPrank();

        _setDefaultPricingModule(_token0);
        _setDefaultPricingModule(_token1);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE);

        deal(_token0, address(almProxy), 10_000_000 * _unit0);
        deal(_token1, address(almProxy), 10_000_000 * _unit1);
    }

    /**********************************************************************************************/
    /*** Value and price helper functions                                                       ***/
    /**********************************************************************************************/

    // Value of `amount` base units of `token` (in `_SCALE` precision), at the live price of one
    // base unit.
    function _getValue(address token, uint256 amount) internal view returns (uint256) {
        return amount * _getLivePrice(token);
    }

    function _getAssetUnit(address token) internal view returns (uint256) {
        return 10 ** IERC20Like(_isVault[token] ? IERC4626Like(token).asset() : token).decimals();
    }

    function _getPriceX96AtTick(int24 tick) internal pure returns (uint256) {
        uint256 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);

        return FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 96);
    }

    // Ratio by which raw prices are converted into relative prices, i.e. `price1 / price0`
    // (same as in the facet).
    function _getRatio() internal view returns (uint256 numerator, uint256 denominator) {
        numerator   = _getLivePrice(_token1);
        denominator = _getLivePrice(_token0);
    }

    // Price relative to the fair price (1e18 = parity) at a raw `tick`, rounded the same way as
    // in the facet.
    function _getPriceAtRawTick(int24 tick, bool roundUp) internal view returns (uint256) {
        ( uint256 numerator, uint256 denominator ) = _getRatio();

        if (!roundUp) {
            return FullMath.mulDiv(
                FullMath.mulDiv(_getPriceX96AtTick(tick), numerator, denominator),
                1e18,
                1 << 96
            );
        }

        return FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(_getPriceX96AtTick(tick), numerator, denominator),
            1e18,
            1 << 96
        );
    }

    // Relative price (1e18 = parity) at an underlying tick, i.e. a tick of the equivalent pool
    // between the underlying assets of the tokens, which only depends on the decimals of the
    // assets.
    function _getPriceAtUnderlyingTick(int24 tick, bool roundUp) internal view returns (uint256) {
        uint256 assetUnit0 = _getAssetUnit(_token0);
        uint256 assetUnit1 = _getAssetUnit(_token1);

        if (!roundUp) {
            return FullMath.mulDiv(
                FullMath.mulDiv(_getPriceX96AtTick(tick), assetUnit0, assetUnit1),
                1e18,
                1 << 96
            );
        }

        return FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(_getPriceX96AtTick(tick), assetUnit0, assetUnit1),
            1e18,
            1 << 96
        );
    }

    function _isValidTickLower(int24 tick) internal view returns (bool) {
        return _getPriceAtRawTick(tick, false) >= _tickLowerMinPrice;
    }

    function _isValidTickUpper(int24 tick) internal view returns (bool) {
        return _getPriceAtRawTick(tick, true) <= _tickUpperMaxPrice;
    }

    // Lowest raw tick that satisfies `_tickLowerMinPrice`.
    function _getLowestValidTickLower() internal view returns (int24 tick) {
        tick = _getFairTick();

        while (_isValidTickLower(tick))  --tick;
        while (!_isValidTickLower(tick)) ++tick;
    }

    // Highest raw tick that satisfies `_tickUpperMaxPrice`.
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

    // Raw sqrt price at which 1 base unit of token0 / price0 == 1 base unit of token1 / price1,
    // i.e. raw price (token1 base units per token0 base unit) = price0 / price1.
    function _getFairSqrtPriceX96() internal view returns (uint160) {
        return uint160(
            Math.sqrt(
                FullMath.mulDiv(
                    _getLivePrice(_token0),
                    1 << 192,
                    _getLivePrice(_token1)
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
        uint256 valueIn = _getValue(tokenIn, amountIn);

        // Binary search, as the value is monotonic in the amount.
        uint256 low  = 0;
        uint256 high = Math.min(
            type(uint128).max,
            type(uint256).max / (_getLivePrice(tokenOut) * 1e18)
        );

        while (low < high) {
            uint256 mid = (low + high) / 2;

            if (_getValue(tokenOut, mid) * 1e18 >= valueIn * maxSlippage) high = mid;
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

    // Sets the tick limits to the relative prices at the underlying ticks `tickLowerMin` and
    // `tickUpperMax`.
    function _setTickLimits(int24 tickLowerMin, int24 tickUpperMax) internal {
        _tickLowerMinPrice = _getPriceAtUnderlyingTick(tickLowerMin, false);
        _tickUpperMaxPrice = _getPriceAtUnderlyingTick(tickUpperMax, true);

        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setTickLimits({
            poolId            : _poolId,
            tickLowerMinPrice : _tickLowerMinPrice,
            tickUpperMaxPrice : _tickUpperMaxPrice,
            maxTickSpacing    : 100
        });
    }

    function _setPricingModule(address token, address module) internal {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setPricingModule(token, module);
    }

    function _deployDefaultPricingModule(address token) internal returns (address module) {
        if (_isVault[token]) {
            address assetPricingModule = address(
                new StablePricingModule(
                    SPARK_PROXY,
                    _SCALE,
                    IERC20Like(IERC4626Like(token).asset()).decimals()
                )
            );

            _assetPricingModules[token] = assetPricingModule;

            module = address(
                new BoundedVaultPricingModule(
                    SPARK_PROXY,
                    _SCALE,
                    token,
                    assetPricingModule,
                    _MAX_GROWTH_PER_YEAR
                )
            );
        } else {
            module = address(
                new StablePricingModule(SPARK_PROXY, _SCALE, IERC20Like(token).decimals())
            );
        }
    }

    // Deploys and registers a `BoundedVaultPricingModule` for vault tokens, and a
    // `StablePricingModule` for non-vault tokens.
    function _setDefaultPricingModule(address token) internal {
        address module = _deployDefaultPricingModule(token);

        _pricingModules[token] = module;

        _setPricingModule(token, module);
    }

    function _setMaxSlippage(uint256 maxSlippage) internal {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setMaxSlippage(_poolId, maxSlippage);
    }

    // Live exchange rate of `vault` at `SAMPLE_SHARES` (1e36 base units of shares).
    function _getLiveRate(address vault) internal view returns (uint256) {
        return IERC4626Like(vault).convertToAssets(1e36);
    }

    // Live price of one base unit of `token` (in `_SCALE` precision), computed the same way as in
    // the corresponding pricing module.
    function _getLivePrice(address token) internal view returns (uint256) {
        if (!_isVault[token]) return _SCALE / (10 ** IERC20Like(token).decimals());

        uint256 assetPrice = _SCALE / _getAssetUnit(token);

        return FullMath.mulDiv(_getLiveRate(token), assetPrice, 1e36);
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

    // Expects mint, increase, swaps in both directions, and decrease to revert with `reason`.
    function _assertAllOpsRevert(
        uint256        tokenId,
        int24          tickLower,
        int24          tickUpper,
        bytes   memory reason
    )
        internal
    {
        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, reason);

        vm.expectRevert(reason);
        this.externalDecrease(tokenId);
    }

    // Decreases `_liquidity` of the position, and asserts that the aggregate withdraw rate limit
    // is charged with the given per-base-unit prices of the tokens.
    function _assertDecreaseChargedAtPrices(
        uint256 tokenId,
        uint256 price0,
        uint256 price1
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

        assertEq(
            withdrawLimit - rateLimits.getCurrentRateLimit(_aggregateWithdrawLimitKey),
            amount0 * price0 + amount1 * price1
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

        vm.expectRevert("UniswapV4Facet/tickLower-price-too-low");
        this.externalMint(tickLower - 1, tickUpper);

        vm.expectRevert("UniswapV4Facet/tickUpper-price-too-high");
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

        vm.expectRevert("UniswapV4Facet/tickLower-price-too-low");
        this.externalIncrease(tokenId);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE - 1);

        vm.expectRevert("UniswapV4Facet/tickUpper-price-too-high");
        this.externalIncrease(tokenId);

        _setTickLimits(_fairUnderlyingTick - _TICK_RANGE, _fairUnderlyingTick + _TICK_RANGE);

        _increase(tokenId);

        assertEq(
            IPositionManagerLike(_UNISWAP_V4_POSITION_MANAGER).getPositionLiquidity(tokenId),
            _liquidity * 2
        );
    }

    /**********************************************************************************************/
    /*** Pricing module tests (all pools)                                                       ***/
    /**********************************************************************************************/

    function test_uniswapV4_pricingModuleRequired() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        // With no fallback, unsetting either token's module makes all operations revert.
        _setPricingModule(_token0, address(0));

        _assertAllOpsRevert(tokenId, tickLower, tickUpper, "UniswapV4Facet/pricing-module-not-set");

        _setPricingModule(_token0, _pricingModules[_token0]);
        _setPricingModule(_token1, address(0));

        _assertAllOpsRevert(tokenId, tickLower, tickUpper, "UniswapV4Facet/pricing-module-not-set");

        _setPricingModule(_token1, _pricingModules[_token1]);

        _increase(tokenId);
    }

    function test_uniswapV4_pricingModuleScaleMismatch() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        address otherScaleModule = address(
            new StablePricingModule(SPARK_PROXY, 1e24, IERC20Like(_token0).decimals())
        );

        _setPricingModule(_token0, otherScaleModule);

        _assertAllOpsRevert(tokenId, tickLower, tickUpper, "UniswapV4Facet/scale-mismatch");

        _setPricingModule(_token0, _pricingModules[_token0]);

        _increase(tokenId);
    }

    function test_uniswapV4_pricingModuleZeroPriceReverts() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        vm.mockCall(
            _pricingModules[_token0],
            abi.encodeCall(IPricingModule.currentPrice, ()),
            abi.encode(uint256(0))
        );

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "UniswapV4Facet/zero-price");

        // Withdrawals use `lastPrice()` and are not blocked.
        _assertDecreaseChargedAtPrices(
            tokenId,
            IPricingModule(_pricingModules[_token0]).lastPrice(),
            IPricingModule(_pricingModules[_token1]).lastPrice()
        );
    }

    function test_uniswapV4_pricingModuleNonDecreaseUsesCurrentPriceOnly() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        _setMaxSlippage(0.99e18);

        // Non-decrease operations call `currentPrice()` directly and do not depend on `lastPrice()`.
        vm.mockCallRevert(_pricingModules[_token0], abi.encodeCall(IPricingModule.lastPrice, ()), "");
        vm.mockCallRevert(_pricingModules[_token1], abi.encodeCall(IPricingModule.lastPrice, ()), "");

        uint256 tokenId = _mint(tickLower, tickUpper);

        _increase(tokenId);

        uint128 amountIn = uint128(1_000 * _unit0);
        _swap(_poolId, _token0, amountIn, _getLowestAmountOutMin(_token0, _token1, amountIn, 0.99e18));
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
abstract contract UniswapV4_YieldBearing_Tests is UniswapV4_PricingModules_TestBase {

    /**********************************************************************************************/
    /*** Aggregate rate limit tests                                                             ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_aggregateRateLimitsInValue() external {
        uint256 balance0 = IERC20Like(_token0).balanceOf(address(almProxy));
        uint256 balance1 = IERC20Like(_token1).balanceOf(address(almProxy));

        uint256 tokenId = _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        uint256 amount0 = balance0 - IERC20Like(_token0).balanceOf(address(almProxy));
        uint256 amount1 = balance1 - IERC20Like(_token1).balanceOf(address(almProxy));

        assertGt(amount0, 0);
        assertGt(amount1, 0);

        uint256 value = _getValue(_token0, amount0) + _getValue(_token1, amount1);

        // Vault shares are valued at more than 1.0 of the denomination per whole share.
        assertGt(
            value,
            _toNormalizedAmount(_token0, amount0) * 1e18 + _toNormalizedAmount(_token1, amount1) * 1e18
        );

        // Aggregate rate limit is charged in module value units, per-asset rate limits are
        // charged in token amounts.
        assertApproxEqAbs(
            100_000_000 * _SCALE - rateLimits.getCurrentRateLimit(_aggregateDepositLimitKey),
            value,
            2e30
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
            100_000_000 * _SCALE - rateLimits.getCurrentRateLimit(_aggregateWithdrawLimitKey),
            _getValue(_token0, amount0) + _getValue(_token1, amount1),
            2e30
        );

        assertEq(100_000_000 * _unit0 - rateLimits.getCurrentRateLimit(_token0WithdrawLimitKey), amount0);
        assertEq(100_000_000 * _unit1 - rateLimits.getCurrentRateLimit(_token1WithdrawLimitKey), amount1);
    }

    /**********************************************************************************************/
    /*** Vault module config tests                                                              ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_vaultModuleScaleMismatch() external {
        address wrongScaleAssetPricingModule = address(
            new StablePricingModule(
                SPARK_PROXY,
                1e24,
                IERC20Like(IERC4626Like(_vault).asset()).decimals()
            )
        );

        vm.expectRevert("VaultPricingModule/scale-mismatch");
        new BoundedVaultPricingModule(
            SPARK_PROXY,
            _SCALE,
            _vault,
            wrongScaleAssetPricingModule,
            _MAX_GROWTH_PER_YEAR
        );
    }

    function test_uniswapV4_yieldBearing_moduleRecordsInitialRate() external {
        skip(1 days);

        BoundedVaultPricingModule module = new BoundedVaultPricingModule(
            SPARK_PROXY,
            _SCALE,
            _vault,
            _assetPricingModules[_vault],
            0.1e18
        );

        assertEq(module.owner(),              SPARK_PROXY);
        assertEq(module.scale(),              _SCALE);
        assertEq(module.vault(),              _vault);
        assertEq(module.assetPricingModule(), _assetPricingModules[_vault]);
        assertEq(module.lastRate(),           _getLiveRate(_vault));
        assertEq(module.refTimestamp(),       block.timestamp);
        assertEq(module.maxGrowthPerYear(),   0.1e18);

        // The price of a whole share is above 1.0 of the denomination, as the vault has accrued yield.
        assertGt(module.lastPrice(), _SCALE / (10 ** IERC20Like(_vault).decimals()));
    }

    /**********************************************************************************************/
    /*** Reference rate tests                                                                   ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_refRateMovesUpOnMint() external {
        BoundedVaultPricingModule module = BoundedVaultPricingModule(_pricingModules[_vault]);

        uint256 lastRate = module.lastRate();

        skip(1 days);

        uint256 rate = _getLiveRate(_vault);

        // The vault has accrued yield.
        assertGt(rate, lastRate);

        vm.expectEmit(address(module));
        emit IVaultPricingModule.RateCheckpointed(rate);

        // NOTE: Ticks away from the boundaries, so that the position remains valid as yield accrues.
        uint256 tokenId = _mint(
            _getLowestValidTickLower()  + _TICK_RANGE / 2,
            _getHighestValidTickUpper() - _TICK_RANGE / 2
        );

        assertEq(module.lastRate(),     rate);
        assertEq(module.refTimestamp(), block.timestamp);

        // The allowed rate range is narrowed down to the current rate.
        ( uint256 minRate, uint256 maxRate ) = module.getRateLimits();

        assertEq(minRate, rate);
        assertEq(maxRate, rate);

        // Decreasing does not move the reference rate.
        skip(1 days);

        vm.prank(allocator);
        mainnetController.uniswapV4_decreasePosition(_poolId, tokenId, _liquidity, 0, 0);

        assertEq(module.lastRate(),     rate);
        assertEq(module.refTimestamp(), block.timestamp - 1 days);

        // Increasing does.
        _increase(tokenId);

        assertEq(module.lastRate(),     _getLiveRate(_vault));
        assertEq(module.refTimestamp(), block.timestamp);
    }

    function test_uniswapV4_yieldBearing_refRateMovesUpOnSwap() external {
        BoundedVaultPricingModule module = BoundedVaultPricingModule(_pricingModules[_vault]);

        _setMaxSlippage(0.99e18);

        skip(1 days);

        uint256 rate = _getLiveRate(_vault);

        assertGt(rate, module.lastRate());

        uint128 amountIn = uint128(1_000 * _unit1);

        _swap(_poolId, _token1, amountIn, _getLowestAmountOutMin(_token1, _token0, amountIn, 0.99e18));

        assertEq(module.lastRate(),     rate);
        assertEq(module.refTimestamp(), block.timestamp);
    }

    function test_uniswapV4_yieldBearing_refRateUnchangedWithoutYield() external {
        BoundedVaultPricingModule module = BoundedVaultPricingModule(_pricingModules[_vault]);

        uint256 lastRate     = module.lastRate();
        uint256 refTimestamp = module.refTimestamp();

        skip(1 days);

        // The exchange rate did not change, so the growth allowance keeps accumulating.
        _mockRate(_vault, lastRate);

        assertEq(_getLiveRate(_vault), lastRate);

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        assertEq(module.lastRate(),     lastRate);
        assertEq(module.refTimestamp(), refTimestamp);
    }

    /**********************************************************************************************/
    /*** Allowed rate range tests                                                               ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_rateBelowRef() external {
        BoundedVaultPricingModule module = BoundedVaultPricingModule(_pricingModules[_vault]);

        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        uint256 lastRate   = module.lastRate();
        uint256 lastPrice0 = IPricingModule(_pricingModules[_token0]).lastPrice();
        uint256 lastPrice1 = IPricingModule(_pricingModules[_token1]).lastPrice();

        skip(1 days);

        // The exchange rate drops just below the reference rate, which is never accepted.
        _mockRate(_vault, lastRate - 1);

        assertLt(_getLiveRate(_vault), lastRate);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "BoundedVaultPricingModule/rate-out-of-bounds");

        // Withdrawals are never blocked, and are charged at the last checkpointed price.
        _assertDecreaseChargedAtPrices(tokenId, lastPrice0, lastPrice1);

        assertEq(module.lastRate(), lastRate);

        // Resetting the module's checkpoint accepts the lower rate.
        vm.prank(SPARK_PROXY);
        module.resetCheckpoint();

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());
    }

    function test_uniswapV4_yieldBearing_rateAboveMax() external {
        BoundedVaultPricingModule module = BoundedVaultPricingModule(_pricingModules[_vault]);

        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        skip(1 days);

        ( , uint256 maxRate ) = module.getRateLimits();

        // The allowed rate range has grown by `_MAX_GROWTH_PER_YEAR` over one day.
        uint256 lastRate = module.lastRate();

        assertEq(
            maxRate,
            lastRate + FullMath.mulDiv(lastRate, _MAX_GROWTH_PER_YEAR * 1 days, 1e18 * 365 days)
        );

        // Boundary is inclusive.
        _mockRate(_vault, maxRate);

        assertLe(_getLiveRate(_vault), maxRate);

        _mint(_getLowestValidTickLower(), _getHighestValidTickUpper());

        assertEq(module.lastRate(), maxRate);

        uint256 lastPrice0 = IPricingModule(_pricingModules[_token0]).lastPrice();
        uint256 lastPrice1 = IPricingModule(_pricingModules[_token1]).lastPrice();

        // Above the max rate, all actions adding exposure revert.
        skip(1 days);

        ( , maxRate ) = module.getRateLimits();

        _mockRate(_vault, maxRate + 1);

        assertGt(_getLiveRate(_vault), maxRate);

        _assertAddingExposureReverts(tokenId, tickLower, tickUpper, "BoundedVaultPricingModule/rate-out-of-bounds");

        // Withdrawals are never blocked, and are charged at the last checkpointed price.
        assertEq(module.lastPrice(), _vault == _token0 ? lastPrice0 : lastPrice1);

        _assertDecreaseChargedAtPrices(tokenId, lastPrice0, lastPrice1);
    }

    function test_uniswapV4_yieldBearing_convertToAssetsReverts() external {
        int24 tickLower = _getLowestValidTickLower();
        int24 tickUpper = _getHighestValidTickUpper();

        uint256 tokenId = _mint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        // Expected prices on withdrawal, i.e. the last checkpointed prices.
        uint256 lastPrice0 = IPricingModule(_pricingModules[_token0]).lastPrice();
        uint256 lastPrice1 = IPricingModule(_pricingModules[_token1]).lastPrice();

        vm.mockCallRevert(_vault, abi.encodeWithSelector(IERC4626Like.convertToAssets.selector), "");

        vm.expectRevert();
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert();
        this.externalIncrease(tokenId);

        vm.expectRevert();
        this.externalSwap(_token1, uint128(1_000 * _unit1), 0);

        // Withdrawals are never blocked, and are charged at the last checkpointed price.
        _assertDecreaseChargedAtPrices(tokenId, lastPrice0, lastPrice1);
    }

    function test_uniswapV4_yieldBearing_manipulatedRateRejected() external {
        ( uint256 numeratorBefore, uint256 denominatorBefore ) = _getRatio();

        // The vault rate is manipulated to double.
        _mockRate(_vault, _getLiveRate(_vault) * 2);

        // NOTE: Derive the expected shift of the valid raw tick range from the change of the
        //       price ratio: ~6931 ticks if only one token changes, ~0 if both change equally.
        ( uint256 numeratorAfter, uint256 denominatorAfter ) = _getRatio();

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

        // The manipulated rate is outside of the allowed range, so all actions are rejected.
        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        this.externalMint(tickLower, tickUpper);

        _setMaxSlippage(0.99e18);

        uint128 amountIn = uint128(1_000 * 10 ** IERC20Like(_other).decimals());

        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        this.externalSwap(_other, amountIn, 0);

        // The position would have been accepted if the manipulated rate was checkpointed.
        vm.prank(SPARK_PROXY);
        BoundedVaultPricingModule(_pricingModules[_vault]).resetCheckpoint();

        _mint(tickLower, tickUpper);
    }

    /**********************************************************************************************/
    /*** Vault helper functions                                                                 ***/
    /**********************************************************************************************/

    // Mocks the exchange rate sampled by `VaultPricingModule` (`1e36` base units of shares).
    function _mockRate(address vault, uint256 rate) internal {
        vm.mockCall(
            vault,
            abi.encodeCall(IERC4626Like.convertToAssets, (1e36)),
            abi.encode(rate)
        );
    }

    /**********************************************************************************************/
    /*** Swap max slippage tests                                                                ***/
    /**********************************************************************************************/

    function test_uniswapV4_yieldBearing_swap_token0ToToken1_maxSlippageInValue() external {
        _test_swap_maxSlippageInValue(_token0, _token1, 10_000 * _unit0);
    }

    function test_uniswapV4_yieldBearing_swap_token1ToToken0_maxSlippageInValue() external {
        _test_swap_maxSlippageInValue(_token1, _token0, 10_000 * _unit1);
    }

    function _test_swap_maxSlippageInValue(address tokenIn, address tokenOut, uint256 amountIn)
        internal
    {
        vm.prank(SPARK_PROXY);
        mainnetController.uniswapV4_setMaxSlippage(_poolId, 0.999e18);

        uint128 amountOutMin = _getLowestAmountOutMin(tokenIn, tokenOut, amountIn, 0.999e18);

        // The lowest valid `amountOutMin` is worth 99.9% of `amountIn` in value terms...
        assertApproxEqRel(
            _getValue(tokenOut, amountOutMin),
            _getValue(tokenIn, amountIn) * 0.999e18 / 1e18,
            1e12
        );

        // ...which differs from 99.9% of `amountIn` in token terms, unless both tokens have the
        // same whole-token value (e.g. sUSDS and sUSDC, if sharing the same exchange rate).
        uint256 unitIn  = 10 ** IERC20Like(tokenIn).decimals();
        uint256 unitOut = 10 ** IERC20Like(tokenOut).decimals();

        if (_getValue(tokenIn, unitIn) != _getValue(tokenOut, unitOut)) {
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
/*** Pegged / Pegged (existing pool, 6 and 18 decimals)                                         ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_PricingModules_USDT_USDS_Tests is UniswapV4_PricingModules_TestBase {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.USDT, false, Ethereum.USDS, false);

        _setUpExistingPool(0xb54ece65cc2ddd3eaec0ad18657470fb043097220273d87368a062c7d4e59180);
    }

    function test_uniswapV4_pricingModules_decimals() external view {
        // Raw price of 1e12 USDS base units per USDT base unit is parity, and underlying ticks
        // are raw ticks, as neither token is a vault.
        assertEq(_fairTick,           276_324);
        assertEq(_fairUnderlyingTick, 276_324);
    }

}

/**************************************************************************************************/
/*** ERC4626 / Pegged                                                                           ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_PricingModules_SUSDS_USDT_Tests is UniswapV4_YieldBearing_Tests {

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

        vm.expectRevert("UniswapV4Facet/tickLower-price-too-low");
        this.externalMint(tickLower, tickUpper);

        vm.expectRevert("UniswapV4Facet/tickLower-price-too-low");
        this.externalIncrease(tokenId);

        // Without any governance action, the allowed raw tick range has moved with the rate.
        int24 newTickLower = _getLowestValidTickLower();
        int24 newTickUpper = _getHighestValidTickUpper();

        assertGt(newTickLower, tickLower + 390);
        assertGt(newTickUpper, tickUpper + 390);

        assertApproxEqAbs(newTickUpper - newTickLower, tickUpper - tickLower, 1);

        vm.expectRevert("UniswapV4Facet/tickLower-price-too-low");
        this.externalMint(newTickLower - 1, newTickUpper);

        vm.expectRevert("UniswapV4Facet/tickUpper-price-too-high");
        this.externalMint(newTickLower, newTickUpper + 1);

        _mint(newTickLower, newTickUpper);
    }

}

/**************************************************************************************************/
/*** ERC4626 / ERC4626 (underlying assets with 18 and 6 decimals)                               ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_PricingModules_SUSDS_SUSDC_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.SUSDS, true, Ethereum.SUSDC, true);

        // NOTE: The exchange rate of sUSDC is derived from `sUSDS.convertToAssets(...)`, so
        //       mocking `sUSDS.convertToAssets(1e36)` would also move sUSDC's rate, whereas mocking
        //       `sUSDC.convertToAssets(1e36)` keeps them independent.
        _vault = _token1;
        _other = _token0;

        _setUpNewPool();
    }

}

/**************************************************************************************************/
/*** Pegged / SparkVault V2 (6 decimal shares and asset)                                        ***/
/**************************************************************************************************/

contract MainnetController_UniswapV4_PricingModules_USDT_SKYUSDT_Tests is UniswapV4_YieldBearing_Tests {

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

contract MainnetController_UniswapV4_PricingModules_SUSDS_SKYUSDT_Tests is UniswapV4_YieldBearing_Tests {

    function setUp() public override {
        super.setUp();

        _setUpTokens(Ethereum.SUSDS, true, Ethereum.SPARK_VAULT_V2_SPUSDT, true);

        _setUpNewPool();
    }

    function _getBlock() internal pure override returns (uint256) {
        return 23784439;  // November 12, 2025 (after the SparkVault V2 skyUSDT deployment)
    }

}
