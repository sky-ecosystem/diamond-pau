// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { StdCheats } from "../../lib/forge-std/src/StdCheats.sol";

import { ReentrancyGuard } from "../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

import { IAccessControls } from "../../src/interfaces/IAccessControls.sol";
import { IALMProxy }       from "../../src/interfaces/IALMProxy.sol";
import { IRateLimits }     from "../../src/interfaces/IRateLimits.sol";
import { ISwapAssetFacet } from "../../src/facets/swap-asset/ISwapAssetFacet.sol";

import { IMainnetControllerFull } from "../interfaces/IMainnetControllerFull.sol";

import { ForkTestBase } from "./ForkTestBase.t.sol";

interface IERC20Like {

    function approve(address spender, uint256 amount) external;

    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    function balanceOf(address account) external view returns (uint256);

    function decimals() external view returns (uint8);

}

interface IUSDTLike {

    function owner() external view returns (address);

    function setParams(uint256 newBasisPoints, uint256 newMaxFee) external;

}

interface IDealLike {

    function deal(address token, address account, uint256 newBalance) external;

}

contract MockCounterpartyController is StdCheats {

    address public proxy;

    int256 internal transferFromOffset;
    int256 internal approveOffset;

    bool internal payWithInitiatorFunds;

    bool internal sendInsteadOfApprove;

    uint256 internal sweepOut;

    constructor(address proxy_) {
        proxy = proxy_;
    }

    function setTransferFromOffset(int256 offset) external {
        transferFromOffset = offset;
    }

    function setApproveOffset(int256 offset) external {
        approveOffset = offset;
    }

    function setSweepOut(uint256 sweepOut_) external {
        sweepOut = sweepOut_;
    }

    // Behaves like a 1.0.0 counterparty, which sends the asset instead of approving it.
    function setSendInsteadOfApprove(bool sendInsteadOfApprove_) external {
        sendInsteadOfApprove = sendInsteadOfApprove_;
    }

    function setPayWithInitiatorFunds(bool payWithInitiatorFunds_) external {
        payWithInitiatorFunds = payWithInitiatorFunds_;
    }

    function swapAsset_completeSwap(address assetOut, address assetIn, uint256 amountOut) external {
        uint256 amountIn = _convertAmount(assetOut, assetIn, amountOut);

        IALMProxy(proxy).doCall(
            assetIn,
            abi.encodeCall(IERC20Like.transferFrom, (msg.sender, proxy, uint256(int256(amountIn) + transferFromOffset)))
        );

        if (sweepOut > 0) {
            IALMProxy(proxy).doCall(assetIn, abi.encodeWithSignature("transfer(address,uint256)", address(0xdead), sweepOut));
        }

        if (payWithInitiatorFunds) {
            deal(assetOut, msg.sender, IERC20Like(assetOut).balanceOf(msg.sender) + amountOut);
            return;
        }

        if (sendInsteadOfApprove) {
            IALMProxy(proxy).doCall(assetOut, abi.encodeWithSignature("transfer(address,uint256)", msg.sender, amountOut));
            return;
        }

        IALMProxy(proxy).doCall(
            assetOut,
            abi.encodeCall(IERC20Like.approve, (msg.sender, uint256(int256(amountOut) + approveOffset)))
        );
    }

    function _convertAmount(address assetFrom, address assetTo, uint256 amount)
        internal
        view
        returns (uint256)
    {
        uint256 decimalsFrom = IERC20Like(assetFrom).decimals();
        uint256 decimalsTo   = IERC20Like(assetTo).decimals();

        return decimalsFrom <= decimalsTo
            ? amount * (10 ** (decimalsTo - decimalsFrom))
            : amount / (10 ** (decimalsFrom - decimalsTo));
    }

}

abstract contract SwapAsset_TestBase is ForkTestBase {

    bytes32 internal constant COUNTERPARTY_DEPLOYMENT_SALT = keccak256("Counterparty_SwapAsset_Test");

    address internal counterpartyAdmin     = makeAddr("counterpartyAdmin");
    address internal counterpartyAllocator = makeAddr("counterpartyAllocator");
    address internal unauthorized          = makeAddr("unauthorized");

    IALMProxy              internal counterpartyProxy;
    IMainnetControllerFull internal counterpartyController;
    IRateLimits            internal counterpartyRateLimits;

    bytes32 internal initiateUSDSToUSDTKey;
    bytes32 internal initiateUSDTToUSDSKey;
    bytes32 internal completeUSDSToUSDTKey;
    bytes32 internal completeUSDTToUSDSKey;

    bytes32 internal completeCounterpartyUSDSToUSDTKey;
    bytes32 internal completeCounterpartyUSDTToUSDSKey;

    function setUp() public override {
        super.setUp();

        // Deploy and Configure the Counterparty PAU

        counterpartyController = IMainnetControllerFull(factory.deployPAU(counterpartyAdmin, COUNTERPARTY_DEPLOYMENT_SALT));

        IAccessControls counterpartyAccessControls = IAccessControls(counterpartyController.accessControls());

        counterpartyRateLimits = IRateLimits(counterpartyController.rateLimits());
        counterpartyProxy      = IALMProxy(counterpartyController.proxy());

        vm.startPrank(counterpartyAdmin);

        vm.label(address(counterpartyProxy),      "CP Proxy");
        vm.label(address(counterpartyController), "CP Controller");

        counterpartyProxy.grantRole(counterpartyProxy.CONTROLLER(),           address(counterpartyController));
        counterpartyRateLimits.grantRole(counterpartyRateLimits.CONTROLLER(), address(counterpartyController));

        counterpartyAccessControls.grantRole(ALLOCATOR_ROLE, counterpartyAllocator);

        bytes32[] memory integrationIds = new bytes32[](1);
        integrationIds[0] = "SWAP_ASSET_FACET";

        counterpartyController.updateIntegrations(integrationIds);

        vm.stopPrank();

        // Set Rate Limits on Mainnet PAU to allow swaps with the Counterparty PAU (in assetOut decimals)

        initiateUSDSToUSDTKey = mainnetController.swapAsset_getInitiateSwapRateLimitKey(Ethereum.USDS, address(counterpartyProxy), address(counterpartyController), Ethereum.USDT);
        initiateUSDTToUSDSKey = mainnetController.swapAsset_getInitiateSwapRateLimitKey(Ethereum.USDT, address(counterpartyProxy), address(counterpartyController), Ethereum.USDS);
        completeUSDSToUSDTKey = mainnetController.swapAsset_getCompleteSwapRateLimitKey(Ethereum.USDS, address(counterpartyProxy), Ethereum.USDT);
        completeUSDTToUSDSKey = mainnetController.swapAsset_getCompleteSwapRateLimitKey(Ethereum.USDT, address(counterpartyProxy), Ethereum.USDS);

        vm.startPrank(Ethereum.SPARK_PROXY);

        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, type(uint256).max, 0);
        rateLimits.setRateLimitData(initiateUSDTToUSDSKey, type(uint256).max, 0);
        rateLimits.setRateLimitData(completeUSDSToUSDTKey, type(uint256).max, 0);
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, type(uint256).max, 0);

        vm.stopPrank();

        // Set Rate Limits on Counterparty PAU to allow swaps with Mainnet PAU (in assetOut decimals)

        completeCounterpartyUSDSToUSDTKey = counterpartyController.swapAsset_getCompleteSwapRateLimitKey(Ethereum.USDS, address(almProxy), Ethereum.USDT);
        completeCounterpartyUSDTToUSDSKey = counterpartyController.swapAsset_getCompleteSwapRateLimitKey(Ethereum.USDT, address(almProxy), Ethereum.USDS);

        vm.startPrank(counterpartyAdmin);

        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDSToUSDTKey, type(uint256).max, 0);
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDTToUSDSKey, type(uint256).max, 0);

        vm.stopPrank();
    }

    function _deployMockCounterpartyController() internal returns (MockCounterpartyController mockController) {
        mockController = new MockCounterpartyController(address(counterpartyProxy));

        vm.startPrank(counterpartyAdmin);
        counterpartyProxy.grantRole(counterpartyProxy.CONTROLLER(), address(mockController));
        vm.stopPrank();

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(
            mainnetController.swapAsset_getInitiateSwapRateLimitKey(Ethereum.USDS, address(counterpartyProxy), address(mockController), Ethereum.USDT),
            type(uint256).max,
            0
        );
        vm.stopPrank();
    }

    function _pullAsCounterpartyProxy(address token, uint256 amount) internal {
        vm.prank(address(counterpartyProxy));
        ( bool success, ) = token.call(
            abi.encodeCall(IERC20Like.transferFrom, (address(almProxy), address(counterpartyProxy), amount))
        );
        assertTrue(success);
    }

}

contract MainnetController_SwapAsset_Tests is SwapAsset_TestBase {

    /**********************************************************************************************/
    /*** initiateSwap Tests                                                                     ***/
    /**********************************************************************************************/

    function test_initiateSwap_reentrancy() external {
        _setControllerEntered();
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        mainnetController.swapAsset_initiateSwap(address(0), address(0), address(0), 0);
    }

    function test_initiateSwap_notAllocator() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            ALLOCATOR_ROLE
        ));
        mainnetController.swapAsset_initiateSwap(address(0), address(0), address(0), 0);
    }

    function test_initiateSwap_invalidCounterpartyController() external {
        vm.startPrank(counterpartyAdmin);
        counterpartyProxy.revokeRole(counterpartyProxy.CONTROLLER(), address(counterpartyController));
        vm.stopPrank();

        vm.expectRevert("SwapAssetFacet/invalid-counterparty-controller");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_zeroMaxAmount() external {
        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, 0, 0);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_rateLimitBoundary() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, 1_000_000e18, 0);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18 + 1);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_precisionLossBoundary() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18 + 1e12);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6 + 1);

        vm.expectRevert("SwapAssetFacet/precision-loss");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18 + 1e12 - 1);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18 + 1e12);
    }

    function test_initiateSwap_reentrancy_swapWithSelf() external {
        deal(Ethereum.USDS, address(almProxy), 1_000_000e18);
        deal(Ethereum.USDT, address(almProxy), 1_000_000e6);

        vm.startPrank(Ethereum.SPARK_PROXY);

        rateLimits.setRateLimitData(
            mainnetController.swapAsset_getInitiateSwapRateLimitKey(Ethereum.USDS, address(almProxy), address(mainnetController), Ethereum.USDT),
            type(uint256).max,
            0
        );

        rateLimits.setRateLimitData(
            mainnetController.swapAsset_getCompleteSwapRateLimitKey(Ethereum.USDT, address(almProxy), Ethereum.USDS),
            type(uint256).max,
            0
        );

        vm.stopPrank();

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mainnetController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_amountOutMismatchBoundary() external {
        MockCounterpartyController mockCounterpartyController = _deployMockCounterpartyController();

        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        mockCounterpartyController.setTransferFromOffset(-1);

        vm.expectRevert("SwapAssetFacet/amountOut-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        mockCounterpartyController.setTransferFromOffset(1);

        vm.expectRevert("Usds/insufficient-allowance");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        mockCounterpartyController.setTransferFromOffset(0);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_amountOutMismatch_sameAsset() external {
        vm.expectRevert("SwapAssetFacet/same-asset");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDS, 1_000_000e18);
    }

    function test_initiateSwap_counterpartyApprovalBoundary() external {
        MockCounterpartyController mockCounterpartyController = _deployMockCounterpartyController();

        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        mockCounterpartyController.setApproveOffset(-1);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        mockCounterpartyController.setApproveOffset(0);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.balanceOf(address(almProxy)), 1_000_000e18);
        assertEq(usdt.balanceOf(address(almProxy)), 1_000_000e6);

        mockCounterpartyController.setApproveOffset(1);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.balanceOf(address(almProxy)), 0);
        assertEq(usdt.balanceOf(address(almProxy)), 2_000_000e6);

        assertEq(usdt.allowance(address(counterpartyProxy), address(almProxy)), 1);
    }

    function test_initiateSwap_feeOnTransferAssetOut_amountOutMismatch() external {
        deal(Ethereum.USDT, address(almProxy),          1_000_000e6);
        deal(Ethereum.USDS, address(counterpartyProxy), 1_000_000e18);

        // Setting fees on USDT
        vm.prank(IUSDTLike(Ethereum.USDT).owner());
        IUSDTLike(Ethereum.USDT).setParams(1, 1);

        vm.expectRevert("SwapAssetFacet/amountOut-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_initiateSwap_feeOnTransferAssetIn_amountInMismatch() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        vm.prank(IUSDTLike(Ethereum.USDT).owner());
        IUSDTLike(Ethereum.USDT).setParams(1, 1);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_counterpartyCannotPayWithInitiatorFunds() external {
        MockCounterpartyController mockCounterpartyController = _deployMockCounterpartyController();

        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        mockCounterpartyController.setPayWithInitiatorFunds(true);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_keepsExistingAllowance() external {
        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        // Counterparty pays for a swap and does not pull its USDS yet.

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e18);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e18);

        _pullAsCounterpartyProxy(Ethereum.USDS, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);
    }

    function test_initiateSwap_doesNotRestoreSpentAllowance() external {
        MockCounterpartyController mockCounterpartyController = _deployMockCounterpartyController();

        deal(Ethereum.USDS, address(almProxy),          3_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        // Counterparty spends part of its earlier approval during the call and moves the excess
        // out of its proxy, so the amountOut check passes.

        mockCounterpartyController.setTransferFromOffset(400_000e18);
        mockCounterpartyController.setSweepOut(400_000e18);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 600_000e18);

        assertEq(usds.balanceOf(address(almProxy)), 1_600_000e18);
        assertEq(usdt.balanceOf(address(almProxy)), 2_000_000e6);
    }

    function test_initiateSwap_existingCounterpartyAllowanceNotCountedAsPayment() external {
        MockCounterpartyController mockCounterpartyController = _deployMockCounterpartyController();

        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        // Counterparty has an approval left from an earlier swap and sends USDT instead of
        // approving it (as a 1.0.0 counterparty does).

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        mockCounterpartyController.setSendInsteadOfApprove(true);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        // Without the existing approval it reverts as well.

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 0);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(mockCounterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_keepsExistingCounterpartyAllowance() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usdt.allowance(address(counterpartyProxy), address(almProxy)), 1_000_000e6);

        assertEq(usdt.balanceOf(address(almProxy)),          1_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 1_000_000e6);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 1_000_000e18);
    }

    function test_initiateSwap_transferFromFailedOnReturnFalse() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        vm.mockCall(
            Ethereum.USDT,
            abi.encodeCall(IERC20Like.transferFrom, (address(counterpartyProxy), address(almProxy), 1_000_000e6)),
            abi.encode(false)
        );

        vm.expectRevert("SwapAssetFacet/transfer-from-failed");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_transferFromFailedOnNonStandardReturnData() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        vm.mockCall(
            Ethereum.USDT,
            abi.encodeCall(IERC20Like.transferFrom, (address(counterpartyProxy), address(almProxy), 1_000_000e6)),
            abi.encode(bytes32(0), bytes32(0))
        );

        vm.expectRevert("SwapAssetFacet/transfer-from-failed");
        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_initiateSwap_usdsToUSDT() external {
        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 3_000_000e6);

        vm.startPrank(Ethereum.SPARK_PROXY);
        // `maxAmount = 10m`, `lastAmount = 5m` so we can see increases.
        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(initiateUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        vm.startPrank(counterpartyAdmin);
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        assertEq(usds.balanceOf(address(almProxy)),          2_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 0);

        assertEq(usdt.balanceOf(address(almProxy)),          0);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 3_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 5_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 5_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 5_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 5_000_000e6);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 0);

        vm.record();

        vm.expectEmit(address(counterpartyController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(almProxy),
            Ethereum.USDT,
            Ethereum.USDS,
            1_000_000e6,
            1_000_000e18
        );

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetInitiateSwap(
            address(counterpartyProxy),
            Ethereum.USDS,
            Ethereum.USDT,
            1_000_000e18,
            1_000_000e6
        );

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        _assertReentrancyGuardWrittenToTwice();
        _assertReentrancyGuardWrittenToTwice(address(counterpartyController));

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 1_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          1_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 2_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 4_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 6_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 6_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 4_000_000e6);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 0);
        assertEq(usdt.allowance(address(counterpartyProxy), address(almProxy)), 0);
    }

    function test_initiateSwap_usdtToUSDS() external {
        deal(Ethereum.USDT, address(almProxy),          2_000_000e6);
        deal(Ethereum.USDS, address(counterpartyProxy), 3_000_000e18);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(initiateUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        vm.startPrank(counterpartyAdmin);
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 3_000_000e18);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 5_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 5_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 5_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 5_000_000e6);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);

        vm.record();

        vm.expectEmit(address(counterpartyController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(almProxy),
            Ethereum.USDS,
            Ethereum.USDT,
            1_000_000e18,
            1_000_000e6
        );

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetInitiateSwap(
            address(counterpartyProxy),
            Ethereum.USDT,
            Ethereum.USDS,
            1_000_000e6,
            1_000_000e18
        );

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        _assertReentrancyGuardWrittenToTwice();
        _assertReentrancyGuardWrittenToTwice(address(counterpartyController));

        assertEq(usdt.balanceOf(address(almProxy)),          1_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 1_000_000e6);

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 6_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 4_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 4_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 6_000_000e6);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);
        assertEq(usds.allowance(address(counterpartyProxy), address(almProxy)), 0);
    }

    function test_initiateSwap_usdtToUSDS_skipIncreaseRateLimit() external {
        deal(Ethereum.USDT, address(almProxy),          2_000_000e6);
        deal(Ethereum.USDS, address(counterpartyProxy), 3_000_000e18);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(initiateUSDTToUSDSKey, 10_000_000e6, 0, 5_000_000e6, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(initiateUSDSToUSDTKey, 0, 0);
        vm.stopPrank();

        vm.startPrank(counterpartyAdmin);
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        counterpartyRateLimits.setRateLimitData(completeCounterpartyUSDTToUSDSKey, 0, 0);
        vm.stopPrank();

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 3_000_000e18);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 0);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 5_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 5_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 0);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);

        vm.record();

        vm.expectEmit(address(counterpartyController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(almProxy),
            Ethereum.USDS,
            Ethereum.USDT,
            1_000_000e18,
            1_000_000e6
        );

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetInitiateSwap(
            address(counterpartyProxy),
            Ethereum.USDT,
            Ethereum.USDS,
            1_000_000e6,
            1_000_000e18
        );

        vm.prank(allocator);
        mainnetController.swapAsset_initiateSwap(address(counterpartyController), Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        _assertReentrancyGuardWrittenToTwice();
        _assertReentrancyGuardWrittenToTwice(address(counterpartyController));

        assertEq(usdt.balanceOf(address(almProxy)),          1_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 1_000_000e6);

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(rateLimits.getCurrentRateLimit(initiateUSDSToUSDTKey), 0);
        assertEq(rateLimits.getCurrentRateLimit(initiateUSDTToUSDSKey), 4_000_000e6);

        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDSToUSDTKey), 4_000_000e18);
        assertEq(counterpartyRateLimits.getCurrentRateLimit(completeCounterpartyUSDTToUSDSKey), 0);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);
        assertEq(usds.allowance(address(counterpartyProxy), address(almProxy)), 0);
    }

    /**********************************************************************************************/
    /*** completeSwap Tests                                                                     ***/
    /**********************************************************************************************/

    function test_completeSwap_reentrancy() external {
        _setControllerEntered();
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        mainnetController.swapAsset_completeSwap(address(0), address(0), 0);
    }

    function test_completeSwap_precisionLossBoundary() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18 + 1e12);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6 + 1);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6 + 1);

        vm.expectRevert("SwapAssetFacet/precision-loss");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18 + 1e12 - 1);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18 + 1e12);
    }

    function test_completeSwap_zeroMaxAmount() external {
        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(unauthorized);
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, 0, 0);

        vm.expectRevert("RateLimits/zero-maxAmount");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_rateLimitBoundary() external {
        deal(Ethereum.USDS, address(counterpartyProxy), 1_000_000e18 + 1e12);
        deal(Ethereum.USDT, address(almProxy),          1_000_000e6 + 1);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18 + 1e12);

        vm.prank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, 1_000_000e6, 0);

        vm.expectRevert("RateLimits/rate-limit-exceeded");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6 + 1);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_counterpartyApprovalBoundary_usdsToUSDT() external {
        deal(Ethereum.USDS, address(almProxy),          1_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6 - 1);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        // USDT requires resetting to zero before changing a non-zero allowance.
        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 0);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);
    }

    function test_completeSwap_counterpartyApprovalBoundary_usdtToUSDS() external {
        deal(Ethereum.USDT, address(almProxy),          1_000_000e6);
        deal(Ethereum.USDS, address(counterpartyProxy), 1_000_000e18);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18 - 1);

        vm.expectRevert("SwapAssetFacet/amountIn-mismatch");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_transferFromFailedOnReturnFalse() external {
        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.mockCall(
            Ethereum.USDS,
            abi.encodeCall(IERC20Like.transferFrom, (address(counterpartyProxy), address(almProxy), 1_000_000e18)),
            abi.encode(false)
        );

        vm.expectRevert("SwapAssetFacet/transfer-from-failed");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_transferFromFailedOnNonStandardReturnData() external {
        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.mockCall(
            Ethereum.USDS,
            abi.encodeCall(IERC20Like.transferFrom, (address(counterpartyProxy), address(almProxy), 1_000_000e18)),
            abi.encode(bytes32(0), bytes32(0))
        );

        vm.expectRevert("SwapAssetFacet/transfer-from-failed");
        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_transferFromSuccessNoReturnData() external {
        deal(Ethereum.USDT, address(almProxy), 1_000_000e6);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.mockCall(
            Ethereum.USDS,
            abi.encodeCall(IERC20Like.transferFrom, (address(counterpartyProxy), address(almProxy), 1_000_000e18)),
            ""
        );

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);
    }

    function test_completeSwap_addsToExistingAllowance() external {
        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 2_000_000e6);

        assertEq(usdt.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 0);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 2_000_000e6);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e18);

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 2_000_000e18);

        _pullAsCounterpartyProxy(Ethereum.USDS, 2_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);
    }

    function test_completeSwap_usdsToUSDT() external {
        deal(Ethereum.USDS, address(almProxy),          2_000_000e18);
        deal(Ethereum.USDT, address(counterpartyProxy), 3_000_000e6);

        vm.startPrank(Ethereum.SPARK_PROXY);
        // `maxAmount = 10m`, `lastAmount = 5m` so we can see increases.
        rateLimits.setRateLimitData(completeUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        assertEq(usds.balanceOf(address(almProxy)),          2_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 0);

        assertEq(usdt.balanceOf(address(almProxy)),          0);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 3_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 5_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 5_000_000e6);

        vm.prank(address(counterpartyProxy));
        IERC20Like(Ethereum.USDT).approve(address(almProxy), 1_000_000e6);

        vm.record();

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(counterpartyProxy),
            Ethereum.USDS,
            Ethereum.USDT,
            1_000_000e18,
            1_000_000e6
        );

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDS, Ethereum.USDT, 1_000_000e18);

        _assertReentrancyGuardWrittenToTwice();

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e18);

        _pullAsCounterpartyProxy(Ethereum.USDS, 1_000_000e18);

        assertEq(usds.allowance(address(almProxy), address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 1_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          1_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 2_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 4_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 6_000_000e6);
    }

    function test_completeSwap_usdtToUSDS() external {
        deal(Ethereum.USDS, address(counterpartyProxy), 2_000_000e18);
        deal(Ethereum.USDT, address(almProxy),          3_000_000e6);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(completeUSDSToUSDTKey, 10_000_000e18, 0, 5_000_000e18, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, 10_000_000e6,  0, 5_000_000e6,  vm.getBlockTimestamp());
        vm.stopPrank();

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          3_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 5_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 5_000_000e6);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.record();

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(counterpartyProxy),
            Ethereum.USDT,
            Ethereum.USDS,
            1_000_000e6,
            1_000_000e18
        );

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        _assertReentrancyGuardWrittenToTwice();

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e6);

        _pullAsCounterpartyProxy(Ethereum.USDT, 1_000_000e6);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 1_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 1_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 6_000_000e18);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 4_000_000e6);
    }

    function test_completeSwap_usdtToUSDS_skipIncreaseRateLimit() external {
        deal(Ethereum.USDS, address(counterpartyProxy), 2_000_000e18);
        deal(Ethereum.USDT, address(almProxy),          3_000_000e6);

        vm.startPrank(Ethereum.SPARK_PROXY);
        rateLimits.setRateLimitData(completeUSDTToUSDSKey, 10_000_000e6, 0, 5_000_000e6, vm.getBlockTimestamp());
        rateLimits.setRateLimitData(completeUSDSToUSDTKey, 0, 0);
        vm.stopPrank();

        assertEq(usds.balanceOf(address(almProxy)),          0);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 2_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          3_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 0);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 0);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 5_000_000e6);

        vm.prank(address(counterpartyProxy));
        usds.approve(address(almProxy), 1_000_000e18);

        vm.record();

        vm.expectEmit(address(mainnetController));
        emit ISwapAssetFacet.SwapAssetCompleteSwap(
            address(counterpartyProxy),
            Ethereum.USDT,
            Ethereum.USDS,
            1_000_000e6,
            1_000_000e18
        );

        vm.prank(address(counterpartyProxy));
        mainnetController.swapAsset_completeSwap(Ethereum.USDT, Ethereum.USDS, 1_000_000e6);

        _assertReentrancyGuardWrittenToTwice();

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 1_000_000e6);

        _pullAsCounterpartyProxy(Ethereum.USDT, 1_000_000e6);

        assertEq(usdt.allowance(address(almProxy), address(counterpartyProxy)), 0);

        assertEq(usds.balanceOf(address(almProxy)),          1_000_000e18);
        assertEq(usds.balanceOf(address(counterpartyProxy)), 1_000_000e18);

        assertEq(usdt.balanceOf(address(almProxy)),          2_000_000e6);
        assertEq(usdt.balanceOf(address(counterpartyProxy)), 1_000_000e6);

        assertEq(rateLimits.getCurrentRateLimit(completeUSDSToUSDTKey), 0);
        assertEq(rateLimits.getCurrentRateLimit(completeUSDTToUSDSKey), 4_000_000e6);
    }

}
