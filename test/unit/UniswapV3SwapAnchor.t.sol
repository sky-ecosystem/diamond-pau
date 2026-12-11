// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Test } from "../../lib/forge-std/src/Test.sol";

import { ERC20 } from "../../lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

import { FullMath } from "../../lib/dss-allocator/src/funnels/uniV3/FullMath.sol";

import { UniswapV3Facet } from "../../src/facets/uniswap-v3/UniswapV3Facet.sol";

contract MockToken is ERC20 {

    uint8 internal immutable _decimals;

    constructor(uint8 decimals_) ERC20("Mock", "MOCK") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

}

contract MockAccessControls {

    function hasRole(bytes32, address) external pure returns (bool) {
        return true;
    }

}

contract MockRateLimits {

    function triggerRateLimitDecrease(bytes32, uint256 amount) external pure returns (uint256) {
        return amount;
    }

}

contract MockProxy {

    function doCall(address target, bytes calldata data) external returns (bytes memory result) {
        bool success;

        ( success, result ) = target.call(data);

        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
    }

}

contract MockPool {

    address public token0;
    address public token1;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function fee() external pure returns (uint24) {
        return 100;
    }

    function observe(uint32[] calldata)
        external
        pure
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives                    = new int56[](2);
        secondsPerLiquidityCumulativeX128s = new uint160[](2);

        secondsPerLiquidityCumulativeX128s[1] = 1;
    }

}

contract MockSwapRouter {

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24  fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    uint256 internal _amountSpent;
    uint256 internal _amountOut;

    function setAmounts(uint256 amountSpent, uint256 amountOut) external {
        _amountSpent = amountSpent;
        _amountOut   = amountOut;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external returns (uint256) {
        ERC20(params.tokenIn).transferFrom(msg.sender, address(this), _amountSpent);
        MockToken(params.tokenOut).mint(params.recipient, _amountOut);

        return _amountOut;
    }

}

contract UniswapV3FacetHarness is UniswapV3Facet {

    constructor(address router_, address accessControls, address proxy, address rateLimits)
        UniswapV3Facet(address(1), router_)
    {
        SharedControllerStorage storage $ = _getSharedControllerStorage();

        $.accessControls = accessControls;
        $.proxy          = proxy;
        $.rateLimits     = rateLimits;
    }

}

contract UniswapV3SwapAnchorTests is Test {

    UniswapV3FacetHarness harness;
    MockProxy             proxy;
    MockSwapRouter        router;

    function setUp() public {
        proxy  = new MockProxy();
        router = new MockSwapRouter();

        harness = new UniswapV3FacetHarness(
            address(router),
            address(new MockAccessControls()),
            address(proxy),
            address(new MockRateLimits())
        );
    }

    function _setUpPool(uint8 decimalsIn, uint8 decimalsOut, uint256 swapMaxSlippage)
        internal
        returns (address pool, address tokenIn)
    {
        tokenIn = address(new MockToken(decimalsIn));
        pool    = address(new MockPool(tokenIn, address(new MockToken(decimalsOut))));

        harness.setMaxTickDelta(pool, 1);
        harness.setTWAPSecondsAgo(pool, 1 hours);
        harness.setSwapMaxSlippage(pool, swapMaxSlippage);
    }

    function _swap(address pool, address tokenIn, uint256 amountIn, uint256 amountSpent, uint256 amountOut)
        internal
        returns (uint256)
    {
        router.setAmounts(amountSpent, amountOut);

        MockToken(tokenIn).mint(address(proxy), amountIn);

        return harness.swap(pool, tokenIn, amountIn, 1, 1);
    }

    function _expectSwapRevert(
        address        pool,
        address        tokenIn,
        uint256        amountIn,
        uint256        amountSpent,
        uint256        amountOut,
        string  memory reason
    )
        internal
    {
        router.setAmounts(amountSpent, amountOut);

        MockToken(tokenIn).mint(address(proxy), amountIn);

        vm.expectRevert(bytes(reason));
        harness.swap(pool, tokenIn, amountIn, 1, 1);
    }

    function test_swap_swapMaxSlippageNotSet() public {
        ( address pool, address tokenIn ) = _setUpPool(6, 6, 0);

        harness.setMaxSlippage(pool, 0.999e18);

        _expectSwapRevert(
            pool,
            tokenIn,
            1_000_000e6,
            1_000_000e6,
            1_000_000e6,
            "UniswapV3Facet/swap-max-slippage-not-set"
        );
    }

    function test_swap_maxSlippageNotSet() public {
        ( address pool, address tokenIn ) = _setUpPool(6, 6, 0.999e18);

        assertEq(harness.getMaxSlippage(pool), 0);

        _expectSwapRevert(
            pool,
            tokenIn,
            1_000_000e6,
            1_000_000e6,
            999_000e6 - 1,
            "UniswapV3Facet/amount-out-below-bound"
        );

        assertEq(_swap(pool, tokenIn, 1_000_000e6, 1_000_000e6, 999_000e6), 999_000e6);
    }

    function test_swap_boundIgnoresMaxSlippage() public {
        ( address pool, address tokenIn ) = _setUpPool(18, 6, 0.999e18);

        harness.setMaxSlippage(pool, 1);

        _expectSwapRevert(
            pool,
            tokenIn,
            1_000_000e18,
            1_000_000e18,
            999_000e6 - 1,
            "UniswapV3Facet/amount-out-below-bound"
        );

        harness.setMaxSlippage(pool, 1e18);

        assertEq(_swap(pool, tokenIn, 1_000_000e18, 1_000_000e18, 999_000e6), 999_000e6);
    }

    function test_swap_boundUsesAmountSpent() public {
        ( address pool, address tokenIn ) = _setUpPool(6, 18, 0.999e18);

        _expectSwapRevert(
            pool,
            tokenIn,
            1_000_000e6,
            500_000e6,
            499_500e18 - 1,
            "UniswapV3Facet/amount-out-below-bound"
        );

        assertEq(_swap(pool, tokenIn, 1_000_000e6, 500_000e6, 499_500e18), 499_500e18);
    }

    function testFuzz_swap_amountOutBound(
        uint256 amountSpent,
        uint256 unspent,
        uint8   decimalsIn,
        uint8   decimalsOut,
        uint256 swapMaxSlippage
    )
        public
    {
        decimalsIn      = uint8(bound(decimalsIn,  0, 18));
        decimalsOut     = uint8(bound(decimalsOut, 0, 18));
        amountSpent     = bound(amountSpent,     1, 1e40);
        unspent         = bound(unspent,         0, 1e40);
        swapMaxSlippage = bound(swapMaxSlippage, 1, 1e18);

        ( address pool, address tokenIn ) = _setUpPool(decimalsIn, decimalsOut, swapMaxSlippage);

        uint256 threshold = FullMath.mulDiv(
            amountSpent * 10 ** decimalsOut / 10 ** decimalsIn,
            swapMaxSlippage,
            1e18
        );

        uint256 exactThreshold = FullMath.mulDiv(
            amountSpent * 10 ** decimalsOut,
            swapMaxSlippage,
            10 ** decimalsIn * 1e18
        );

        assertLe(threshold, exactThreshold);
        assertLe(exactThreshold - threshold, 1);

        uint256 amountIn = amountSpent + unspent;

        if (threshold > 1) {
            _expectSwapRevert(
                pool,
                tokenIn,
                amountIn,
                amountSpent,
                threshold - 1,
                "UniswapV3Facet/amount-out-below-bound"
            );
        }

        uint256 amountOut = threshold == 0 ? 1 : threshold;

        assertEq(_swap(pool, tokenIn, amountIn, amountSpent, amountOut), amountOut);
    }

}
