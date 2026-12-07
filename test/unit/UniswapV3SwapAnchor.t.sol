// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Test } from "../../lib/forge-std/src/Test.sol";

import { FullMath } from "../../lib/dss-allocator/src/funnels/uniV3/FullMath.sol";

import { UniswapV3Facet } from "../../src/facets/uniswap-v3/UniswapV3Facet.sol";

contract UniswapV3FacetHarness is UniswapV3Facet {

    constructor() UniswapV3Facet(address(1), address(1)) {}

    function validateMinAmount(uint256 minAmount, uint256 expectedAmount, uint256 maxSlippage)
        external
        pure
    {
        _validateMinAmount(minAmount, expectedAmount, maxSlippage);
    }

}

contract UniswapV3SwapAnchorTests is Test {

    UniswapV3FacetHarness harness;

    function setUp() public {
        harness = new UniswapV3FacetHarness();
    }

    function _previousThreshold(uint256 spent, uint8 dIn, uint8 dOut, uint256 maxSlippage)
        internal
        pure
        returns (uint256)
    {
        return FullMath.mulDiv(spent * 10 ** dOut, maxSlippage, 10 ** dIn * 1e18);
    }

    function _expectedAmount(uint256 spent, uint8 dIn, uint8 dOut)
        internal
        pure
        returns (uint256)
    {
        return spent * 10 ** dOut / 10 ** dIn;
    }

    function testFuzz_swapAnchor_matchesPreviousThreshold(
        uint256 spent,
        uint8   dIn,
        uint8   dOut,
        uint256 maxSlippage
    )
        public
    {
        dIn         = uint8(bound(dIn,  0, 18));
        dOut        = uint8(bound(dOut, 0, 18));
        spent       = bound(spent, dOut >= dIn ? 1 : 10 ** (dIn - dOut), 1e40);
        maxSlippage = bound(maxSlippage, 1, 1e18);

        uint256 expected     = _expectedAmount(spent, dIn, dOut);
        uint256 newThreshold = FullMath.mulDiv(expected, maxSlippage, 1e18);
        uint256 oldThreshold = _previousThreshold(spent, dIn, dOut, maxSlippage);

        harness.validateMinAmount(newThreshold, expected, maxSlippage);

        if (newThreshold != 0) {
            vm.expectRevert("UniswapV3Facet/min-amount-below-bound");
            harness.validateMinAmount(newThreshold - 1, expected, maxSlippage);
        }

        if (dOut >= dIn) {
            assertEq(newThreshold, oldThreshold);
            return;
        }

        assertLe(newThreshold, oldThreshold);
        assertLe(oldThreshold - newThreshold, 1);

        // Unrounded thresholds scaled by 10 ** dIn * 1e18: the gap stays below one base unit.
        assertLt(
            spent * 10 ** dOut * maxSlippage - expected * 10 ** dIn * maxSlippage,
            10 ** dIn * 1e18
        );
    }

    function testFuzz_swapAnchor_zeroExpectedAmount(
        uint256 spent,
        uint8   dIn,
        uint8   dOut,
        uint256 maxSlippage,
        uint256 amountOut
    )
        public
    {
        dIn         = uint8(bound(dIn,  0, 18));
        dOut        = uint8(bound(dOut, 0, 18));
        spent       = dOut >= dIn ? 0 : bound(spent, 0, 10 ** (dIn - dOut) - 1);
        maxSlippage = bound(maxSlippage, 1, 1e18);
        amountOut   = bound(amountOut, 1, type(uint128).max);

        assertEq(_expectedAmount(spent, dIn, dOut), 0);
        assertEq(_previousThreshold(spent, dIn, dOut, maxSlippage), 0);

        harness.validateMinAmount(0, 0, maxSlippage);

        vm.expectRevert("UniswapV3Facet/min-amount-below-bound");
        harness.validateMinAmount(amountOut, 0, maxSlippage);
    }

}
