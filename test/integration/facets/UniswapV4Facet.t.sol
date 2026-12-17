// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { ReentrancyGuard } from "../../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { IEnumerableIntegrations }               from "../../../src/interfaces/IEnumerableIntegrations.sol";
import { IFacet }                                from "../../../src/facets/IFacet.sol";
import { IUniswapV4Facet }                       from "../../../src/facets/uniswap-v4/IUniswapV4Facet.sol";
import { makeAddressBytes32Key, makeBytes32Key } from "../../../src/libraries/RateLimitHelpers.sol";

import { UniswapV4Facet } from "../../../src/facets/uniswap-v4/UniswapV4Facet.sol";

import { Integration_TestBase } from "../TestBase.t.sol";

interface IControllerLike {

    function setMaxSlippage(bytes32 poolId, uint256 maxSlippage) external;

    function setSwapMaxSlippage(bytes32 poolId, uint256 swapMaxSlippage) external;

    function setTickLimits(
        bytes32 poolId,
        uint256 tickLowerMinUsdPrice,
        uint256 tickUpperMaxUsdPrice,
        uint24  maxTickSpacing
    ) external;

    function setTokenConfig(
        address                   token,
        IUniswapV4Facet.TokenKind kind,
        uint256                   maxGrowthPerYear
    ) external;

    function getMaxSlippage(bytes32 poolId) external view returns (uint256);

    function getSwapMaxSlippage(bytes32 poolId) external view returns (uint256);

    function getTickLimits(bytes32 poolId)
        external
        view
        returns (uint256 tickLowerMinUsdPrice, uint256 tickUpperMaxUsdPrice, uint24 maxTickSpacing);

    function getTokenConfig(address token)
        external
        view
        returns (
            IUniswapV4Facet.TokenKind kind,
            address                   asset,
            uint256                   refUsdPrice,
            uint256                   refTimestamp,
            uint256                   maxGrowthPerYear
        );

    function getUsdPriceLimits(address token)
        external
        view
        returns (uint256 minUsdPrice, uint256 maxUsdPrice);

    function getAggregateDepositRateLimitKey(bytes32 poolId) external pure returns (bytes32);

    function getAssetDepositRateLimitKey(bytes32 poolId, address token) external pure returns (bytes32);

    function getSwapRateLimitKey(bytes32 poolId, address token) external pure returns (bytes32);

    function getAggregateWithdrawRateLimitKey(bytes32 poolId) external pure returns (bytes32);

    function getAssetWithdrawRateLimitKey(bytes32 poolId, address token) external pure returns (bytes32);

    function permit2() external view returns (address);

    function positionManager() external view returns (address);

    function router() external view returns (address);

    function updateIntegrations(bytes32[] memory integrationIds) external;

}

contract Controller_UniswapV4Facet_Tests is Integration_TestBase {

    bytes32 internal constant _POOL_ID = 0x8aa4e11cbdf30eedc92100f4c8a31ff748e201d44712cc8c90d189edaa8e4e47;

    IControllerLike internal controller;

    function setUp() external {
        controller = IControllerLike(_deploy());

        address facet = address(new UniswapV4Facet({
            permit2_         : makeAddr("permit2"),
            positionManager_ : makeAddr("positionManager"),
            router_          : makeAddr("router")
        }));

        vm.label(facet, "UniswapV4Facet");

        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](17);

        wires[0] = IEnumerableIntegrations.Wire(
            IControllerLike.setMaxSlippage.selector,
            IUniswapV4Facet.setMaxSlippage.selector
        );

        wires[1] = IEnumerableIntegrations.Wire(
            IControllerLike.setTickLimits.selector,
            IUniswapV4Facet.setTickLimits.selector
        );

        wires[2] = IEnumerableIntegrations.Wire(
            IControllerLike.getMaxSlippage.selector,
            IUniswapV4Facet.getMaxSlippage.selector
        );

        wires[3] = IEnumerableIntegrations.Wire(
            IControllerLike.getTickLimits.selector,
            IUniswapV4Facet.getTickLimits.selector
        );

        wires[4] = IEnumerableIntegrations.Wire(
            IControllerLike.getAggregateDepositRateLimitKey.selector,
            IUniswapV4Facet.getAggregateDepositRateLimitKey.selector
        );

        wires[5] = IEnumerableIntegrations.Wire(
            IControllerLike.getAssetDepositRateLimitKey.selector,
            IUniswapV4Facet.getAssetDepositRateLimitKey.selector
        );

        wires[6] = IEnumerableIntegrations.Wire(
            IControllerLike.getSwapRateLimitKey.selector,
            IUniswapV4Facet.getSwapRateLimitKey.selector
        );

        wires[7] = IEnumerableIntegrations.Wire(
            IControllerLike.getAggregateWithdrawRateLimitKey.selector,
            IUniswapV4Facet.getAggregateWithdrawRateLimitKey.selector
        );

        wires[8] = IEnumerableIntegrations.Wire(
            IControllerLike.getAssetWithdrawRateLimitKey.selector,
            IUniswapV4Facet.getAssetWithdrawRateLimitKey.selector
        );

        wires[9] = IEnumerableIntegrations.Wire(
            IControllerLike.permit2.selector,
            IUniswapV4Facet.permit2.selector
        );

        wires[10] = IEnumerableIntegrations.Wire(
            IControllerLike.positionManager.selector,
            IUniswapV4Facet.positionManager.selector
        );

        wires[11] = IEnumerableIntegrations.Wire(
            IControllerLike.router.selector,
            IUniswapV4Facet.router.selector
        );

        wires[12] = IEnumerableIntegrations.Wire(
            IControllerLike.setTokenConfig.selector,
            IUniswapV4Facet.setTokenConfig.selector
        );

        wires[13] = IEnumerableIntegrations.Wire(
            IControllerLike.getTokenConfig.selector,
            IUniswapV4Facet.getTokenConfig.selector
        );

        wires[14] = IEnumerableIntegrations.Wire(
            IControllerLike.getUsdPriceLimits.selector,
            IUniswapV4Facet.getUsdPriceLimits.selector
        );

        wires[15] = IEnumerableIntegrations.Wire(
            IControllerLike.setSwapMaxSlippage.selector,
            IUniswapV4Facet.setSwapMaxSlippage.selector
        );

        wires[16] = IEnumerableIntegrations.Wire(
            IControllerLike.getSwapMaxSlippage.selector,
            IUniswapV4Facet.getSwapMaxSlippage.selector
        );

        IEnumerableIntegrations.Config memory config = IEnumerableIntegrations.Config(facet, wires);

        vm.prank(beaconAdmin);
        beacon.setIntegration("UNISWAP_V4_FACET", config);

        bytes32[] memory integrationIds = new bytes32[](1);
        integrationIds[0] = "UNISWAP_V4_FACET";

        vm.prank(admin);
        controller.updateIntegrations(integrationIds);
    }

    /**********************************************************************************************/
    /*** Constructor Tests                                                                      ***/
    /**********************************************************************************************/

    function test_constructor_zeroPermit2() external {
        vm.expectRevert("UniswapV4Facet/zero-permit2");
        new UniswapV4Facet(address(0), address(0), address(0));
    }

    function test_constructor_zeroPositionManager() external {
        vm.expectRevert("UniswapV4Facet/zero-position-manager");
        new UniswapV4Facet(makeAddr("permit2"), address(0), address(0));
    }

    function test_constructor_zeroRouter() external {
        vm.expectRevert("UniswapV4Facet/zero-router");
        new UniswapV4Facet(makeAddr("permit2"), makeAddr("positionManager"), address(0));
    }

    function test_constructor() external {
        address permit2         = makeAddr("permit2");
        address positionManager = makeAddr("positionManager");
        address router          = makeAddr("router");

        UniswapV4Facet facet = new UniswapV4Facet(permit2, positionManager, router);

        assertEq(facet.permit2(),         permit2);
        assertEq(facet.positionManager(), positionManager);
        assertEq(facet.router(),          router);
    }

    /**********************************************************************************************/
    /*** Immutables Tests                                                                       ***/
    /**********************************************************************************************/

    function test_immutables() external {
        assertEq(controller.permit2(),         makeAddr("permit2"));
        assertEq(controller.positionManager(), makeAddr("positionManager"));
        assertEq(controller.router(),          makeAddr("router"));
    }

    /**********************************************************************************************/
    /*** setMaxSlippage Tests                                                                   ***/
    /**********************************************************************************************/

    function test_setMaxSlippage_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setMaxSlippage(bytes32(0), 0);
    }

    function test_setMaxSlippage_notAdmin() external {
        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                unauthorized,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(unauthorized);
        controller.setMaxSlippage(bytes32(0), 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                allocator,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(allocator);
        controller.setMaxSlippage(bytes32(0), 0);
    }

    function test_setMaxSlippage_zeroPoolId() external {
        vm.expectRevert("UniswapV4Facet/zero-pool-id");
        vm.prank(admin);
        controller.setMaxSlippage(bytes32(0), 0.98e18);
    }

    function test_setMaxSlippage_invalidMaxSlippage() external {
        vm.expectRevert("UniswapV4Facet/invalid-max-slippage");
        vm.prank(admin);
        controller.setMaxSlippage(_POOL_ID, 1e18 + 1);

        vm.prank(admin);
        controller.setMaxSlippage(_POOL_ID, 1e18); // No slippage is allowed

        vm.prank(admin);
        controller.setMaxSlippage(_POOL_ID, 0); // Unsetting is allowed

        assertEq(controller.getMaxSlippage(_POOL_ID), 0);
    }

    function test_setMaxSlippage() external {
        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4MaxSlippageSet(_POOL_ID, 0.98e18);

        vm.record();

        vm.prank(admin);
        controller.setMaxSlippage(_POOL_ID, 0.98e18);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(controller.getMaxSlippage(_POOL_ID), 0.98e18);
    }

    /**********************************************************************************************/
    /*** setSwapMaxSlippage Tests                                                               ***/
    /**********************************************************************************************/

    function test_setSwapMaxSlippage_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setSwapMaxSlippage(bytes32(0), 0);
    }

    function test_setSwapMaxSlippage_notAdmin() external {
        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                unauthorized,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(unauthorized);
        controller.setSwapMaxSlippage(bytes32(0), 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                allocator,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(allocator);
        controller.setSwapMaxSlippage(bytes32(0), 0);
    }

    function test_setSwapMaxSlippage_zeroPoolId() external {
        vm.expectRevert("UniswapV4Facet/zero-pool-id");
        vm.prank(admin);
        controller.setSwapMaxSlippage(bytes32(0), 0.98e18);
    }

    function test_setSwapMaxSlippage_invalidSwapMaxSlippage() external {
        vm.expectRevert("UniswapV4Facet/invalid-swap-max-slippage");
        vm.prank(admin);
        controller.setSwapMaxSlippage(_POOL_ID, 1e18 + 1);

        vm.prank(admin);
        controller.setSwapMaxSlippage(_POOL_ID, 1e18); // No slippage is allowed

        vm.prank(admin);
        controller.setSwapMaxSlippage(_POOL_ID, 0); // Unsetting is allowed

        assertEq(controller.getSwapMaxSlippage(_POOL_ID), 0);
    }

    function test_setSwapMaxSlippage() external {
        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4SwapMaxSlippageSet(_POOL_ID, 0.98e18);

        vm.record();

        vm.prank(admin);
        controller.setSwapMaxSlippage(_POOL_ID, 0.98e18);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        assertEq(controller.getSwapMaxSlippage(_POOL_ID), 0.98e18);

        // The max slippage for minting and increasing is set separately.
        assertEq(controller.getMaxSlippage(_POOL_ID), 0);
    }

    /**********************************************************************************************/
    /*** ERC-7201 storage location Tests                                                                 ***/
    /**********************************************************************************************/

    function test_facetStorageLocation() external {
        bytes32 location = keccak256(
            abi.encode(uint256(keccak256("sky.pau.storage.UniswapV4Facet.v2")) - 1)
        ) & ~bytes32(uint256(0xff));

        assertEq(location, 0xb1648ee3811ece48155ac3b52c4a65753ce7c5511a1f991349e908df7d7cc700);

        vm.prank(admin);
        controller.setMaxSlippage(_POOL_ID, 0.98e18);
        assertEq(
            uint256(vm.load(address(controller), keccak256(abi.encode(_POOL_ID, location)))),
            0.98e18
        );

        // `swapMaxSlippages` is the fourth mapping of the storage struct.
        vm.prank(admin);
        controller.setSwapMaxSlippage(_POOL_ID, 0.97e18);
        assertEq(
            uint256(
                vm.load(
                    address(controller),
                    keccak256(abi.encode(_POOL_ID, bytes32(uint256(location) + 3)))
                )
            ),
            0.97e18
        );
    }

    /**********************************************************************************************/
    /*** setTickLimits Tests                                                                    ***/
    /**********************************************************************************************/

    function test_setTickLimits_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setTickLimits(bytes32(0), 0, 0, 0);
    }

    function test_setTickLimits_notAdmin() external {
        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                unauthorized,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(unauthorized);
        controller.setTickLimits(bytes32(0), 0, 0, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                allocator,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(allocator);
        controller.setTickLimits(bytes32(0), 0, 0, 0);
    }

    function test_setTickLimits_zeroPoolId() external {
        vm.expectRevert("UniswapV4Facet/zero-pool-id");
        vm.prank(admin);
        controller.setTickLimits(bytes32(0), 0, 0, 0);
    }

    function test_setTickLimits_invalidTicks() external {
        vm.expectRevert("UniswapV4Facet/invalid-ticks");
        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 1, 1, 1); // Reverts when lower >= upper

        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 0, 1, 1); // lower must be less than upper

        vm.expectRevert("UniswapV4Facet/invalid-ticks");
        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 0, 1, 0); // Reverts when maxTickSpacing is zero

        vm.expectRevert("UniswapV4Facet/invalid-ticks");
        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 0, 0, 1); // Reverts: zero ticks only disable limits when maxTickSpacing is also zero

        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 1, 2, 1);

        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 0, 0, 0);
    }

    function test_setTickLimits() external {
        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4TickLimitsSet(_POOL_ID, 0.99e18, 1.01e18, 20);

        vm.record();

        vm.prank(admin);
        controller.setTickLimits(_POOL_ID, 0.99e18, 1.01e18, 20);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        (
            uint256 tickLowerMinUsdPrice,
            uint256 tickUpperMaxUsdPrice,
            uint24  maxTickSpacing
        ) = controller.getTickLimits(_POOL_ID);

        assertEq(tickLowerMinUsdPrice, 0.99e18);
        assertEq(tickUpperMaxUsdPrice, 1.01e18);
        assertEq(maxTickSpacing,       20);
    }

    /**********************************************************************************************/
    /*** setTokenConfig Tests                                                                   ***/
    /**********************************************************************************************/

    function test_setTokenConfig_reentrancy() external {
        _setEntered(address(controller));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        controller.setTokenConfig(address(0), IUniswapV4Facet.TokenKind.NONE, 0);
    }

    function test_setTokenConfig_notAdmin() external {
        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                unauthorized,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(unauthorized);
        controller.setTokenConfig(address(0), IUniswapV4Facet.TokenKind.NONE, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IFacet.AccessControlUnauthorizedAccount.selector,
                allocator,
                DEFAULT_ADMIN_ROLE
            )
        );

        vm.prank(allocator);
        controller.setTokenConfig(address(0), IUniswapV4Facet.TokenKind.NONE, 0);
    }

    function test_setTokenConfig_zeroToken() external {
        vm.expectRevert("UniswapV4Facet/zero-token");
        vm.prank(admin);
        controller.setTokenConfig(address(0), IUniswapV4Facet.TokenKind.PEGGED, 0);
    }

    function test_setTokenConfig_invalidMaxGrowth() external {
        address token = _mockToken("token", 6);
        address vault = _mockVault("vault", _mockToken("asset", 6), 1.05e6);

        vm.expectRevert("UniswapV4Facet/invalid-max-growth");
        vm.prank(admin);
        controller.setTokenConfig(token, IUniswapV4Facet.TokenKind.PEGGED, 1); // Non-vault growth

        vm.expectRevert("UniswapV4Facet/invalid-max-growth");
        vm.prank(admin);
        controller.setTokenConfig(token, IUniswapV4Facet.TokenKind.NONE, 1); // Non-vault growth

        vm.expectRevert("UniswapV4Facet/invalid-max-growth");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 1e18 + 1); // Above 100%

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 1e18); // 100% is allowed

        vm.expectRevert("UniswapV4Facet/invalid-max-growth");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0); // Zero vault growth

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 1); // Min is allowed
    }

    function test_setTokenConfig_nestedVault() external {
        address vault = _mockVault("vault", _mockVault("inner", _mockToken("asset", 6), 1.05e6), 1.05e18);

        vm.expectRevert("UniswapV4Facet/nested-vault");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);
    }

    function test_setTokenConfig_tokenIsVault() external {
        address vault = _mockVault("vault", _mockToken("asset", 6), 1.05e6);

        // A vault can never be valued at par.
        vm.expectRevert("UniswapV4Facet/token-is-vault");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.PEGGED, 0);

        // Clearing the configuration of a vault is allowed.
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.NONE, 0);
    }

    function test_setTokenConfig_invalidUsdPrice() external {
        address vault = _mockVault("vault", _mockToken("asset", 6), 0);

        vm.expectRevert("UniswapV4Facet/invalid-usd-price");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        // Shares with a USD price that does not fit in 128 bits.
        vault = _mockVault("vault-max", _mockToken("asset", 6), uint256(type(uint128).max) + 1);

        vm.expectRevert("UniswapV4Facet/invalid-usd-price");
        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);
    }

    function test_setTokenConfig_pegged() external {
        address token = _mockToken("token", 6);

        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4TokenConfigSet(token, IUniswapV4Facet.TokenKind.PEGGED, address(0), 0, 0);

        vm.record();

        vm.prank(admin);
        controller.setTokenConfig(token, IUniswapV4Facet.TokenKind.PEGGED, 0);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        _assertTokenConfig(token, IUniswapV4Facet.TokenKind.PEGGED, address(0), 0, 0, 0);

        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = controller.getUsdPriceLimits(token);

        assertEq(minUsdPrice, 0);
        assertEq(maxUsdPrice, 0);
    }

    function test_setTokenConfig_vault() external {
        address asset = _mockToken("asset", 6);
        address vault = _mockVault("vault", asset, 1.05e6);

        vm.warp(1_000_000);

        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4TokenConfigSet(vault, IUniswapV4Facet.TokenKind.VAULT, asset, 1.05e18, 0.1e18);

        vm.record();

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        _assertReentrancyGuardWrittenToTwice(address(controller));

        _assertTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, asset, 1.05e18, 1_000_000, 0.1e18);
    }

    function test_setTokenConfig_none() external {
        address asset = _mockToken("asset", 6);
        address vault = _mockVault("vault", asset, 1.05e6);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        vm.expectEmit(address(controller));
        emit IUniswapV4Facet.UniswapV4TokenConfigSet(vault, IUniswapV4Facet.TokenKind.NONE, address(0), 0, 0);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.NONE, 0);

        _assertTokenConfig(vault, IUniswapV4Facet.TokenKind.NONE, address(0), 0, 0, 0);

        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = controller.getUsdPriceLimits(vault);

        assertEq(minUsdPrice, 0);
        assertEq(maxUsdPrice, 0);
    }

    function test_setTokenConfig_reconfigureRecordsCurrentUsdPrice() external {
        address asset = _mockToken("asset", 6);
        address vault = _mockVault("vault", asset, 1.05e6);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        // The exchange rate drops, which is only accepted after reconfiguration.
        _mockExchangeRate(vault, 18, 1.04e6);

        skip(1 days);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.2e18);

        _assertTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, asset, 1.04e18, block.timestamp, 0.2e18);
    }

    /**********************************************************************************************/
    /*** getUsdPriceLimits Tests                                                                ***/
    /**********************************************************************************************/

    function test_getUsdPriceLimits_notConfigured() external {
        address vault = _mockVault("vault", _mockToken("asset", 6), 1.05e6);

        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = controller.getUsdPriceLimits(vault);

        assertEq(minUsdPrice, 0);
        assertEq(maxUsdPrice, 0);
    }

    function test_getUsdPriceLimits_growsLinearlyWithTime() external {
        // 18 decimal shares over a 6 decimal asset.
        address vault = _mockVault("vault", _mockToken("asset", 6), 1.05e6);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        _assertUsdPriceLimits(vault, 1.05e18, 1.05e18);  // No growth allowed at the reference time

        skip(365 days / 2);

        _assertUsdPriceLimits(vault, 1.05e18, 1.1025e18);  // 5% growth after half a year

        skip(365 days / 2);

        _assertUsdPriceLimits(vault, 1.05e18, 1.155e18);  // 10% growth after a year

        skip(365 days);

        _assertUsdPriceLimits(vault, 1.05e18, 1.26e18);  // Linear, not compounded
    }

    function test_getUsdPriceLimits_decimals() external {
        // 6 decimal shares over an 18 decimal asset.
        address vault = _mockVault("vault", _mockToken("asset", 18), 1.05e18);

        vm.mockCall(vault, abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));

        _mockExchangeRate(vault, 6, 1.05e18);

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        skip(365 days);

        _assertUsdPriceLimits(vault, 1.05e18, 1.155e18);
    }

    function test_getUsdPriceLimits_fullPrecisionForLowDecimals() external {
        // 6 decimal shares over a 6 decimal asset (e.g. skyUSDT), where the assets of one whole
        // share only have 1 ppm precision. The USD price must be recorded with full precision,
        // otherwise it moves in steps that jump above the continuously growing max USD price.
        address vault = _mockVault("vault", _mockToken("asset", 6), 1.023456e6);

        vm.mockCall(vault, abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));

        vm.mockCall(vault, abi.encodeWithSignature("convertToAssets(uint256)"), abi.encode(uint256(1.023456e6)));

        vm.mockCall(
            vault,
            abi.encodeWithSignature("convertToAssets(uint256)", 1e6 * 1e18),
            abi.encode(uint256(1.023456999999999999e24))
        );

        vm.prank(admin);
        controller.setTokenConfig(vault, IUniswapV4Facet.TokenKind.VAULT, 0.1e18);

        _assertUsdPriceLimits(vault, 1.023456999999999999e18, 1.023456999999999999e18);
    }

    /**********************************************************************************************/
    /*** Token config helper functions                                                          ***/
    /**********************************************************************************************/

    // Token with code that does not implement `convertToAssets` (i.e. calls succeed with no data).
    function _mockToken(string memory name, uint8 decimals) internal returns (address token) {
        token = makeAddr(string.concat(name, "-", vm.toString(decimals)));

        vm.etch(token, hex"00");

        vm.mockCall(token, abi.encodeWithSignature("decimals()"), abi.encode(decimals));
    }

    // Vault with 18 decimal shares, where one whole share is worth `assetsPerShare` of `asset`.
    function _mockVault(string memory name, address asset, uint256 assetsPerShare)
        internal
        returns (address vault)
    {
        vault = makeAddr(name);

        vm.etch(vault, hex"00");

        vm.mockCall(vault, abi.encodeWithSignature("decimals()"), abi.encode(uint8(18)));
        vm.mockCall(vault, abi.encodeWithSignature("asset()"),    abi.encode(asset));

        _mockExchangeRate(vault, 18, assetsPerShare);
    }

    // Mocks `convertToAssets` for any amount of shares to return `assetsPerShare`, except for the
    // amount of shares used by the facet to sample the USD price (1e18 whole shares), which
    // returns the assets scaled accordingly.
    function _mockExchangeRate(address vault, uint8 shareDecimals, uint256 assetsPerShare) internal {
        vm.mockCall(vault, abi.encodeWithSignature("convertToAssets(uint256)"), abi.encode(assetsPerShare));

        vm.mockCall(
            vault,
            abi.encodeWithSignature("convertToAssets(uint256)", 10 ** shareDecimals * 1e18),
            abi.encode(assetsPerShare * 1e18)
        );
    }

    function _assertTokenConfig(
        address                   token,
        IUniswapV4Facet.TokenKind expectedKind,
        address                   expectedAsset,
        uint256                   expectedRefUsdPrice,
        uint256                   expectedRefTimestamp,
        uint256                   expectedMaxGrowthPerYear
    )
        internal
        view
    {
        (
            IUniswapV4Facet.TokenKind kind,
            address                   asset,
            uint256                   refUsdPrice,
            uint256                   refTimestamp,
            uint256                   maxGrowthPerYear
        ) = controller.getTokenConfig(token);

        assertEq(uint8(kind),      uint8(expectedKind));
        assertEq(asset,            expectedAsset);
        assertEq(refUsdPrice,      expectedRefUsdPrice);
        assertEq(refTimestamp,     expectedRefTimestamp);
        assertEq(maxGrowthPerYear, expectedMaxGrowthPerYear);
    }

    function _assertUsdPriceLimits(address token, uint256 expectedMin, uint256 expectedMax)
        internal
        view
    {
        ( uint256 minUsdPrice, uint256 maxUsdPrice ) = controller.getUsdPriceLimits(token);

        assertEq(minUsdPrice, expectedMin);
        assertEq(maxUsdPrice, expectedMax);
    }

    /**********************************************************************************************/
    /*** getAggregateDepositRateLimitKey Tests                                                  ***/
    /**********************************************************************************************/

    function test_getAggregateDepositRateLimitKey() external {
        bytes32 keyPrefix = keccak256("LIMIT_UNISWAP_V4_DEPOSIT");

        assertEq(controller.getAggregateDepositRateLimitKey(_POOL_ID), makeBytes32Key(keyPrefix, _POOL_ID));
    }

    /**********************************************************************************************/
    /*** getAssetDepositRateLimitKey Tests                                                      ***/
    /**********************************************************************************************/

    function test_getAssetDepositRateLimitKey() external {
        bytes32 keyPrefix = keccak256("LIMIT_UNISWAP_V4_DEPOSIT");
        address token     = makeAddr("token");

        assertEq(
            controller.getAssetDepositRateLimitKey(_POOL_ID, token),
            makeAddressBytes32Key(keyPrefix, token, _POOL_ID)
        );
    }

    /**********************************************************************************************/
    /*** getSwapRateLimitKey Tests                                                              ***/
    /**********************************************************************************************/

    function test_getSwapRateLimitKey() external {
        bytes32 keyPrefix = keccak256("LIMIT_UNISWAP_V4_SWAP");
        address token     = makeAddr("token");

        assertEq(
            controller.getSwapRateLimitKey(_POOL_ID, token),
            makeAddressBytes32Key(keyPrefix, token, _POOL_ID)
        );
    }

    /**********************************************************************************************/
    /*** getAggregateWithdrawRateLimitKey Tests                                                 ***/
    /**********************************************************************************************/

    function test_getAggregateWithdrawRateLimitKey() external {
        bytes32 keyPrefix = keccak256("LIMIT_UNISWAP_V4_WITHDRAW");

        assertEq(
            controller.getAggregateWithdrawRateLimitKey(_POOL_ID),
            makeBytes32Key(keyPrefix, _POOL_ID)
        );
    }

    /**********************************************************************************************/
    /*** getAssetWithdrawRateLimitKey Tests                                                     ***/
    /**********************************************************************************************/

    function test_getAssetWithdrawRateLimitKey() external {
        bytes32 keyPrefix = keccak256("LIMIT_UNISWAP_V4_WITHDRAW");
        address token     = makeAddr("token");

        assertEq(
            controller.getAssetWithdrawRateLimitKey(_POOL_ID, token),
            makeAddressBytes32Key(keyPrefix, token, _POOL_ID)
        );
    }

}
