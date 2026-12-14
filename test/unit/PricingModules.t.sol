// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Test } from "../../lib/forge-std/src/Test.sol";

import { BoundedVaultPricingModule }  from "../../src/facets/uniswap-v4/pricing-modules/BoundedVaultPricingModule.sol";
import { IBoundedVaultPricingModule } from "../../src/facets/uniswap-v4/pricing-modules/IBoundedVaultPricingModule.sol";
import { IPricingModule }             from "../../src/facets/uniswap-v4/pricing-modules/IPricingModule.sol";
import { IVaultPricingModule }        from "../../src/facets/uniswap-v4/pricing-modules/IVaultPricingModule.sol";
import { StablePricingModule }        from "../../src/facets/uniswap-v4/pricing-modules/StablePricingModule.sol";
import { VaultPricingModule }         from "../../src/facets/uniswap-v4/pricing-modules/VaultPricingModule.sol";

// Minimal ERC4626-like vault where `convertToAssets(shares) = shares * rateNumerator / rateDenominator`.
contract MockVault {

    uint256 public rateNumerator;
    uint256 public rateDenominator;

    bool public shouldRevert;

    constructor(uint256 rateNumerator_, uint256 rateDenominator_) {
        setRate(rateNumerator_, rateDenominator_);
    }

    function setRate(uint256 rateNumerator_, uint256 rateDenominator_) public {
        rateNumerator   = rateNumerator_;
        rateDenominator = rateDenominator_;
    }

    function setShouldRevert(bool shouldRevert_) external {
        shouldRevert = shouldRevert_;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        require(!shouldRevert, "MockVault/reverted");

        return shares * rateNumerator / rateDenominator;
    }

}

contract MockPricingModule is IPricingModule {

    uint256 public override scale;
    address public override owner;
    uint256 public price;

    constructor(uint256 scale_, uint256 price_) {
        scale = scale_;
        price = price_;
    }

    function setPrice(uint256 price_) external {
        price = price_;
    }

    function transferOwnership(address newOwner) external override {
        owner = newOwner;
    }

    function currentPrice() external view override returns (uint256) {
        return price;
    }

    function lastPrice() external view override returns (uint256) {
        return price;
    }

}

contract PricingModuleTestBase is Test {

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");

    uint256 internal constant SCALE = 1e36;

}

contract StablePricingModuleTests is PricingModuleTestBase {

    function test_constructor_zeroOwner() external {
        vm.expectRevert("PricingModule/zero-owner");
        new StablePricingModule(address(0), 1e18, 18);
    }

    function test_constructor_zeroScale() external {
        vm.expectRevert("PricingModule/zero-scale");
        new StablePricingModule(owner, 0, 18);
    }

    function test_constructor_invalidDecimals() external {
        vm.expectRevert("StablePricingModule/invalid-decimals");
        new StablePricingModule(owner, 1e18, 78);
    }

    function test_constructor_invalidScale() external {
        vm.expectRevert("StablePricingModule/invalid-scale");
        new StablePricingModule(owner, 1e6, 18);

        vm.expectRevert("StablePricingModule/invalid-scale");
        new StablePricingModule(owner, 1.5e6, 6);
    }

    function test_constructor() external {
        vm.expectEmit();
        emit IPricingModule.OwnershipTransferred(address(0), owner);

        StablePricingModule module = new StablePricingModule(owner, 1e18, 6);

        assertEq(module.owner(), owner);
        assertEq(module.scale(), 1e18);
        assertEq(module.price(), 1e12);
    }

    function test_prices() external {
        StablePricingModule usdc  = new StablePricingModule(owner, 1e18, 6);
        StablePricingModule usds  = new StablePricingModule(owner, 1e18, 18);
        StablePricingModule usdc6 = new StablePricingModule(owner, 1e6, 6);

        assertEq(usdc.currentPrice(), 1e12);
        assertEq(usdc.lastPrice(),    1e12);

        assertEq(usds.currentPrice(), 1);
        assertEq(usds.lastPrice(),    1);

        assertEq(usdc6.currentPrice(), 1);
        assertEq(usdc6.lastPrice(),    1);

        // 1 whole token of each is worth 1.0 of the denomination.
        assertEq(1e6  * usdc.currentPrice(),  1e18);
        assertEq(1e18 * usds.currentPrice(),  1e18);
        assertEq(1e6  * usdc6.currentPrice(), 1e6);
    }

    function test_transferOwnership() external {
        StablePricingModule module = new StablePricingModule(owner, 1e18, 6);

        vm.expectRevert("PricingModule/not-owner");
        vm.prank(alice);
        module.transferOwnership(alice);

        vm.expectRevert("PricingModule/zero-owner");
        vm.prank(owner);
        module.transferOwnership(address(0));

        vm.expectEmit();
        emit IPricingModule.OwnershipTransferred(owner, alice);

        vm.prank(owner);
        module.transferOwnership(alice);

        assertEq(module.owner(), alice);

        // Effective immediately, and the previous owner loses access.
        vm.expectRevert("PricingModule/not-owner");
        vm.prank(owner);
        module.transferOwnership(owner);

        vm.prank(alice);
        module.transferOwnership(owner);

        assertEq(module.owner(), owner);
    }

}

abstract contract VaultPricingModuleTestBase is PricingModuleTestBase {

    // USDC-like asset (6 decimals) and 18 decimals vault shares.
    StablePricingModule internal assetPricingModule;
    MockVault           internal vault;

    VaultPricingModule internal module;

    function setUp() public virtual {
        assetPricingModule = new StablePricingModule(owner, SCALE, 6);

        // 1 share base unit is worth 1.05e-12 asset base units (i.e. 1 whole share = 1.05 whole
        // assets, as the asset has 12 fewer decimals).
        vault = new MockVault(1.05e6, 1e18);

        module = _deploy();
    }

    function _deploy() internal virtual returns (VaultPricingModule);

}

contract VaultPricingModuleTests is VaultPricingModuleTestBase {

    function _deploy() internal override returns (VaultPricingModule) {
        return new VaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule));
    }

    function test_constructor_zeroVault() external {
        vm.expectRevert("VaultPricingModule/zero-vault");
        new VaultPricingModule(owner, SCALE, address(0), address(assetPricingModule));
    }

    function test_constructor_zeroAssetPricingModule() external {
        vm.expectRevert("VaultPricingModule/zero-asset-pricing-module");
        new VaultPricingModule(owner, SCALE, address(vault), address(0));
    }

    function test_constructor_scaleMismatch() external {
        vm.expectRevert("VaultPricingModule/scale-mismatch");
        new VaultPricingModule(owner, 1e6, address(vault), address(assetPricingModule));
    }

    function test_constructor_zeroRate() external {
        vault.setRate(0, 1);

        vm.expectRevert("VaultPricingModule/zero-rate");
        new VaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule));
    }

    function test_constructor() external view {
        assertEq(module.owner(),              owner);
        assertEq(module.scale(),              SCALE);
        assertEq(module.vault(),              address(vault));
        assertEq(module.assetPricingModule(), address(assetPricingModule));

        // 1e36 shares * 1.05e6 / 1e18
        assertEq(module.lastRate(), 1.05e24);
    }

    function test_currentPrice_andLastPrice() external {
        // Price of 1 share base unit: 1.05e-12 asset base units * 1e12 per asset base unit.
        assertEq(module.lastPrice(), 1.05e18);

        skip(365 days);

        vault.setRate(1.06e6, 1e18);

        // Not checkpointed yet.
        assertEq(module.lastPrice(), 1.05e18);

        vm.expectEmit();
        emit IVaultPricingModule.RateCheckpointed(1.06e24);

        assertEq(module.currentPrice(), 1.06e18);

        assertEq(module.lastRate(),  1.06e24);
        assertEq(module.lastPrice(), 1.06e18);

        // Unbounded: also moves down.
        vault.setRate(1.01e6, 1e18);

        assertEq(module.currentPrice(), 1.01e18);
        assertEq(module.lastPrice(),    1.01e18);
    }

    function test_currentPrice_isPermissionless() external {
        vault.setRate(1.06e6, 1e18);

        vm.prank(alice);
        assertEq(module.currentPrice(), 1.06e18);
    }

    function test_currentPrice_zeroRate() external {
        vault.setRate(0, 1);

        vm.expectRevert("VaultPricingModule/zero-rate");
        module.currentPrice();
    }

    function test_currentPrice_zeroPrice() external {
        // A rate that is tiny enough for the price per base unit to round down to zero.
        vault.setRate(1, 1e36);

        vm.expectRevert("VaultPricingModule/zero-price");
        module.currentPrice();
    }

    function test_currentPrice_vaultReverts() external {
        vault.setShouldRevert(true);

        vm.expectRevert("MockVault/reverted");
        module.currentPrice();

        // The last price does not query the vault.
        assertEq(module.lastPrice(), 1.05e18);
    }

    function test_rateSampledWithFullPrecision() external {
        // 6 decimal assets over 18 decimals shares (rate in asset base units per share base unit
        // is 1.023456789012345678e-12) is not lost to rounding.
        vault.setRate(1.023456789012345678e18, 1e30);

        assertEq(module.currentPrice(), 1.023456789012345678e18);
    }

    function test_nestedVault() external {
        // A vault over the shares of the vault above (1 outer share = 1.1 inner shares).
        MockVault outerVault = new MockVault(1.1e18, 1e18);

        VaultPricingModule outerModule = new VaultPricingModule(
            owner,
            SCALE,
            address(outerVault),
            address(module)
        );

        assertEq(outerModule.lastPrice(), 1.155e18);

        vault.setRate(1.06e6, 1e18);

        assertEq(outerModule.lastPrice(), 1.155e18);  // Asset leg is also its last price
        assertEq(outerModule.currentPrice(), 1.166e18);
        assertEq(module.lastPrice(),         1.06e18);
        assertEq(outerModule.lastPrice(),    1.166e18);
    }

}

contract BoundedVaultPricingModuleTests is VaultPricingModuleTestBase {

    uint256 internal constant MAX_GROWTH = 0.1e18;

    BoundedVaultPricingModule internal bounded;

    function _deploy() internal override returns (VaultPricingModule) {
        return bounded = new BoundedVaultPricingModule(
            owner,
            SCALE,
            address(vault),
            address(assetPricingModule),
            MAX_GROWTH
        );
    }

    function test_bounded_currentPrice_andLastPrice() external {
        assertEq(module.lastPrice(), 1.05e18);

        skip(365 days);

        vault.setRate(1.06e6, 1e18);

        assertEq(module.lastPrice(), 1.05e18);  // Not checkpointed yet

        vm.expectEmit();
        emit IVaultPricingModule.RateCheckpointed(1.06e24);

        assertEq(module.currentPrice(), 1.06e18);

        assertEq(module.lastPrice(), 1.06e18);
    }

    function test_bounded_constructor_invalidMaxGrowth() external {
        vm.expectRevert("BoundedVaultPricingModule/invalid-max-growth");
        new BoundedVaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule), 0);

        vm.expectRevert("BoundedVaultPricingModule/invalid-max-growth");
        new BoundedVaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule), 1e18 + 1);

        new BoundedVaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule), 1e18);
        new BoundedVaultPricingModule(owner, SCALE, address(vault), address(assetPricingModule), 1);
    }

    function test_bounded_constructor() external view {
        assertEq(bounded.maxGrowthPerYear(), MAX_GROWTH);
        assertEq(bounded.refTimestamp(),     block.timestamp);
        assertEq(bounded.lastRate(),         1.05e24);
    }

    function test_bounded_getRateLimits_growsLinearlyWithTime() external {
        _assertRateLimits(1.05e24, 1.05e24);

        skip(365 days / 2);
        _assertRateLimits(1.05e24, 1.1025e24);  // 5% after half a year

        skip(365 days / 2);
        _assertRateLimits(1.05e24, 1.155e24);   // 10% after a year

        skip(365 days);
        _assertRateLimits(1.05e24, 1.26e24);    // Linear, not compounded
    }

    function test_bounded_currentPrice_belowRef() external {
        vault.setRate(1.05e6 - 1, 1e18);

        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        module.currentPrice();
    }

    function test_bounded_currentPrice_aboveMax() external {
        skip(365 days);

        vault.setRate(1.155e6 + 1, 1e18);

        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        module.currentPrice();

        vault.setRate(1.155e6, 1e18);

        assertEq(module.currentPrice(), 1.155e18);
    }

    function test_bounded_currentPrice_reAnchorsOnIncrease() external {
        skip(365 days / 2);

        vault.setRate(1.08e6, 1e18);

        assertEq(module.currentPrice(), 1.08e18);

        assertEq(bounded.lastRate(),     1.08e24);
        assertEq(bounded.refTimestamp(), block.timestamp);

        // Growth allowance restarts on top of the new reference.
        _assertRateLimits(1.08e24, 1.08e24);

        skip(365 days);
        _assertRateLimits(1.08e24, 1.188e24);

        // Can not move below the new reference anymore.
        vault.setRate(1.05e6, 1e18);

        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        module.currentPrice();
    }

    function test_bounded_currentPrice_unchangedRateKeepsAccumulatingAllowance() external {
        uint256 refTimestamp = bounded.refTimestamp();

        skip(365 days / 2);

        assertEq(module.currentPrice(), 1.05e18);

        assertEq(bounded.refTimestamp(), refTimestamp);

        _assertRateLimits(1.05e24, 1.1025e24);
    }

    function test_bounded_currentPrice_vaultReverts() external {
        vault.setShouldRevert(true);

        vm.expectRevert("MockVault/reverted");
        module.currentPrice();

        assertEq(module.lastPrice(), 1.05e18);
    }

    function test_bounded_currentPrice_doesNotBoundAssetPrice() external {
        // The asset price is validated by its own module, bounds are on the exchange rate only.
        MockPricingModule mockAssetPricingModule = new MockPricingModule(SCALE, 1e30);

        BoundedVaultPricingModule outer = new BoundedVaultPricingModule(
            owner,
            SCALE,
            address(vault),
            address(mockAssetPricingModule),
            MAX_GROWTH
        );

        mockAssetPricingModule.setPrice(5e30);

        assertEq(outer.lastPrice(),    5.25e18);
        assertEq(outer.currentPrice(), 5.25e18);

        mockAssetPricingModule.setPrice(0.5e30);

        assertEq(outer.lastPrice(),    0.525e18);
        assertEq(outer.currentPrice(), 0.525e18);
    }

    function test_setMaxGrowthPerYear_notOwner() external {
        vm.expectRevert("PricingModule/not-owner");
        vm.prank(alice);
        bounded.setMaxGrowthPerYear(0.2e18);
    }

    function test_setMaxGrowthPerYear_invalid() external {
        vm.expectRevert("BoundedVaultPricingModule/invalid-max-growth");
        vm.prank(owner);
        bounded.setMaxGrowthPerYear(0);

        vm.expectRevert("BoundedVaultPricingModule/invalid-max-growth");
        vm.prank(owner);
        bounded.setMaxGrowthPerYear(1e18 + 1);
    }

    function test_setMaxGrowthPerYear_reAnchors() external {
        skip(365 days);

        vault.setRate(1.01e6, 1e18);  // Below the previous reference

        vm.expectEmit();
        emit IBoundedVaultPricingModule.MaxGrowthPerYearSet(0.2e18);

        vm.expectEmit();
        emit IBoundedVaultPricingModule.CheckpointReset(1.01e24);

        vm.prank(owner);
        bounded.setMaxGrowthPerYear(0.2e18);

        assertEq(bounded.maxGrowthPerYear(), 0.2e18);
        assertEq(bounded.lastRate(),         1.01e24);
        assertEq(bounded.refTimestamp(),     block.timestamp);

        skip(365 days);
        _assertRateLimits(1.01e24, 1.212e24);
    }

    function test_resetCheckpoint_notOwner() external {
        vm.expectRevert("PricingModule/not-owner");
        vm.prank(alice);
        bounded.resetCheckpoint();
    }

    function test_resetCheckpoint_acceptsDropAndJump() external {
        skip(100 days);

        vault.setRate(1.01e6, 1e18);

        vm.expectRevert("BoundedVaultPricingModule/rate-out-of-bounds");
        module.currentPrice();

        vm.expectEmit();
        emit IBoundedVaultPricingModule.CheckpointReset(1.01e24);

        vm.prank(owner);
        bounded.resetCheckpoint();

        assertEq(bounded.lastRate(),     1.01e24);
        assertEq(bounded.refTimestamp(), block.timestamp);
        assertEq(module.lastPrice(),     1.01e18);
        assertEq(module.currentPrice(),  1.01e18);

        // A jump
        vault.setRate(2e6, 1e18);

        vm.prank(owner);
        bounded.resetCheckpoint();

        assertEq(module.currentPrice(), 2e18);
    }

    function test_resetCheckpoint_vaultReverts() external {
        vault.setShouldRevert(true);

        vm.expectRevert("MockVault/reverted");
        vm.prank(owner);
        bounded.resetCheckpoint();
    }

    function test_resetCheckpoint_zeroRate() external {
        vault.setRate(0, 1);

        vm.expectRevert("BoundedVaultPricingModule/zero-rate");
        vm.prank(owner);
        bounded.resetCheckpoint();
    }

    function _assertRateLimits(uint256 expectedMin, uint256 expectedMax) internal view {
        ( uint256 minRate, uint256 maxRate ) = bounded.getRateLimits();

        assertEq(minRate, expectedMin);
        assertEq(maxRate, expectedMax);
    }

}
