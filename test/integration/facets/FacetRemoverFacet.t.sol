// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { ReentrancyGuard } from "../../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { IFacet }                  from "../../../src/facets/IFacet.sol";
import { IFacetRemoverFacet }      from "../../../src/facets/facet-remover/IFacetRemoverFacet.sol";
import { IAccessControls }         from "../../../src/interfaces/IAccessControls.sol";
import { IController }             from "../../../src/interfaces/IController.sol";
import { IEnumerableIntegrations } from "../../../src/interfaces/IEnumerableIntegrations.sol";

import { FacetRemoverFacet } from "../../../src/facets/facet-remover/FacetRemoverFacet.sol";

import { Integration_TestBase } from "../TestBase.t.sol";

contract MockFacet1 {

    function div(uint256 arg) external pure returns (uint256) {
        return arg / 2;
    }

    function mul(uint256 arg) external pure returns (uint256) {
        return arg * 2;
    }

}

contract MockFacet2 {

    function div(uint256 arg) external pure returns (uint256) {
        return arg / 4;
    }

    function mul(uint256 arg) external pure returns (uint256) {
        return arg * 4;
    }

}

interface IControllerLike is IController {

    // NOTE: Unlike in other facet tests, the call selector cannot be the facet's own selector,
    //       since `removeIntegrations(bytes32[])` is hardcoded on the Controller.
    function facetRemover_removeIntegrations(bytes32[] memory ids) external;

    function self() external view returns (address);

    function FACET_REMOVER_ROLE() external pure returns (bytes32);

    function divideBy2(uint256 arg) external pure returns (uint256);

    function multiplyBy2(uint256 arg) external pure returns (uint256);

    function divideBy4(uint256 arg) external pure returns (uint256);

    function multiplyBy4(uint256 arg) external pure returns (uint256);

}

contract Controller_FacetRemoverFacet_Tests is Integration_TestBase {

    bytes32 internal constant FACET_REMOVER_ROLE = keccak256("FACET_REMOVER_ROLE");

    bytes32 internal constant FACET_REMOVER_ID = "FACET_REMOVER_FACET";
    bytes32 internal constant TWO_FACTOR_ID    = "TWO_FACTOR_INTEGRATION";
    bytes32 internal constant FOUR_FACTOR_ID   = "FOUR_FACTOR_INTEGRATION";

    address internal facetRemover = makeAddr("facetRemover");

    address internal facet;

    IControllerLike internal controller;

    function setUp() external {
        controller = IControllerLike(_deploy());

        facet = address(new FacetRemoverFacet());

        vm.label(facet, "FacetRemoverFacet");

        vm.startPrank(beaconAdmin);

        beacon.setIntegration(FACET_REMOVER_ID, _facetRemoverConfig());
        beacon.setIntegration(TWO_FACTOR_ID,    _twoFactorConfig());
        beacon.setIntegration(FOUR_FACTOR_ID,   _fourFactorConfig());

        vm.stopPrank();

        bytes32[] memory integrationIds = new bytes32[](3);
        integrationIds[0] = FACET_REMOVER_ID;
        integrationIds[1] = TWO_FACTOR_ID;
        integrationIds[2] = FOUR_FACTOR_ID;

        vm.startPrank(admin);

        controller.updateIntegrations(integrationIds);

        IAccessControls(controller.accessControls()).grantRole(FACET_REMOVER_ROLE, facetRemover);

        vm.stopPrank();
    }

    /**********************************************************************************************/
    /*** Constructor Tests                                                                      ***/
    /**********************************************************************************************/

    function test_constructor() external {
        FacetRemoverFacet facet_ = new FacetRemoverFacet();

        assertEq(facet_.self(), address(facet_));
    }

    /**********************************************************************************************/
    /*** Immutables and Constants Tests                                                         ***/
    /**********************************************************************************************/

    function test_immutablesAndConstants() external view {
        assertEq(controller.self(),               facet);
        assertEq(controller.FACET_REMOVER_ROLE(), FACET_REMOVER_ROLE);
    }

    /**********************************************************************************************/
    /*** removeIntegrations Tests                                                               ***/
    /**********************************************************************************************/

    function test_removeIntegrations_reentrancy() external {
        _setEntered(address(controller));

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID));
    }

    function test_removeIntegrations_notFacetRemover() external {
        address[3] memory callers = [unauthorized, allocator, admin];

        for (uint256 i = 0; i < callers.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IFacet.AccessControlUnauthorizedAccount.selector,
                    callers[i],
                    FACET_REMOVER_ROLE
                )
            );
            vm.prank(callers[i]);
            controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID));
        }
    }

    function test_removeIntegrations_emptyArray() external {
        vm.expectRevert("FacetRemoverFacet/empty-array");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(new bytes32[](0));
    }

    function test_removeIntegrations_integrationNotFound() external {
        vm.expectRevert("FacetRemoverFacet/integration-not-found");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids("UNKNOWN_INTEGRATION"));
    }

    function test_removeIntegrations_integrationNotFound_duplicateIds() external {
        vm.expectRevert("FacetRemoverFacet/integration-not-found");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID, TWO_FACTOR_ID));
    }

    function test_removeIntegrations_selfRemoval() external {
        vm.expectRevert("FacetRemoverFacet/self-removal");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(FACET_REMOVER_ID));
    }

    function test_removeIntegrations_selfRemoval_inBatch() external {
        vm.expectRevert("FacetRemoverFacet/self-removal");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID, FACET_REMOVER_ID));
    }

    // The same facet installed under a second id is protected as well.
    function test_removeIntegrations_selfRemoval_secondId() external {
        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](1);

        wires[0] = IEnumerableIntegrations.Wire(
            bytes4(keccak256("anotherRemoveIntegrations(bytes32[])")),
            IFacetRemoverFacet.removeIntegrations.selector
        );

        vm.prank(beaconAdmin);
        beacon.setIntegration("FACET_REMOVER_FACET_2", IEnumerableIntegrations.Config(facet, wires));

        vm.prank(admin);
        controller.updateIntegrations(_ids("FACET_REMOVER_FACET_2"));

        vm.expectRevert("FacetRemoverFacet/self-removal");
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids("FACET_REMOVER_FACET_2"));
    }

    function test_removeIntegrations() external {
        assertEq(controller.divideBy2(12),   6);
        assertEq(controller.multiplyBy2(12), 24);
        assertEq(controller.divideBy4(12),   3);
        assertEq(controller.multiplyBy4(12), 48);

        assertEq(beacon.integrations().length,     3);
        assertEq(controller.integrations().length, 3);

        vm.expectEmit(address(controller));
        emit IEnumerableIntegrations.IntegrationRemoved(TWO_FACTOR_ID);

        vm.expectEmit(address(controller));
        emit IEnumerableIntegrations.IntegrationRemoved(FOUR_FACTOR_ID);

        vm.record();

        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID, FOUR_FACTOR_ID));

        _assertReentrancyGuardWrittenToTwice(address(controller));

        // The beacon is untouched, and only the facet remover is left on the controller.
        assertEq(beacon.integrations().length, 3);

        IEnumerableIntegrations.Integration[] memory integrations = controller.integrations();

        assertEq(integrations.length,                 1);
        assertEq(integrations[0].id,                  FACET_REMOVER_ID);
        assertEq(integrations[0].config.facet,        facet);
        assertEq(integrations[0].config.wires.length, 3);

        _assertRemoved(TWO_FACTOR_ID,  IControllerLike.divideBy2.selector, IControllerLike.multiplyBy2.selector);
        _assertRemoved(FOUR_FACTOR_ID, IControllerLike.divideBy4.selector, IControllerLike.multiplyBy4.selector);

        vm.expectRevert(abi.encodeWithSelector(IController.CallSelectorNotWired.selector, IControllerLike.divideBy2.selector));
        controller.divideBy2(12);

        vm.expectRevert(abi.encodeWithSelector(IController.CallSelectorNotWired.selector, IControllerLike.multiplyBy2.selector));
        controller.multiplyBy2(12);

        vm.expectRevert(abi.encodeWithSelector(IController.CallSelectorNotWired.selector, IControllerLike.divideBy4.selector));
        controller.divideBy4(12);

        vm.expectRevert(abi.encodeWithSelector(IController.CallSelectorNotWired.selector, IControllerLike.multiplyBy4.selector));
        controller.multiplyBy4(12);

        // The facet remover itself keeps working.
        assertEq(controller.self(), facet);
    }

    function test_removeIntegrations_single() external {
        vm.expectEmit(address(controller));
        emit IEnumerableIntegrations.IntegrationRemoved(TWO_FACTOR_ID);

        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID));

        assertEq(controller.integrations().length, 2);

        _assertRemoved(TWO_FACTOR_ID, IControllerLike.divideBy2.selector, IControllerLike.multiplyBy2.selector);

        // The other integration is unaffected.
        assertEq(controller.divideBy4(12),   3);
        assertEq(controller.multiplyBy4(12), 48);
    }

    // A removal through the facet leaves the controller in exactly the state that the admin's
    // `Controller.removeIntegrations` leaves it in.
    function test_removeIntegrations_matchesControllerRemoval() external {
        bytes32[] memory ids = _ids(TWO_FACTOR_ID, FOUR_FACTOR_ID);

        uint256 snapshot = vm.snapshotState();

        vm.prank(admin);
        controller.removeIntegrations(ids);

        bytes memory expectedState = _controllerState();

        vm.revertToState(snapshot);

        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(ids);

        assertEq(_controllerState(), expectedState);
    }

    // The removed selectors are fully freed, so the admin can install the integrations again.
    function test_removeIntegrations_thenUpdateIntegrations() external {
        bytes32[] memory ids = _ids(TWO_FACTOR_ID, FOUR_FACTOR_ID);

        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(ids);

        assertEq(controller.integrations().length, 1);

        // The facet remover can only remove.
        vm.expectRevert(abi.encodeWithSelector(IController.NotAdmin.selector, facetRemover));
        vm.prank(facetRemover);
        controller.updateIntegrations(ids);

        vm.prank(admin);
        controller.updateIntegrations(ids);

        assertEq(controller.integrations().length, 3);

        assertEq(controller.divideBy2(12),   6);
        assertEq(controller.multiplyBy2(12), 24);
        assertEq(controller.divideBy4(12),   3);
        assertEq(controller.multiplyBy4(12), 48);
    }

    // The admin can still remove the facet remover through the controller.
    function test_removeIntegrations_adminCanRemoveFacetRemover() external {
        vm.prank(admin);
        controller.removeIntegrations(_ids(FACET_REMOVER_ID));

        vm.expectRevert(
            abi.encodeWithSelector(
                IController.CallSelectorNotWired.selector,
                IControllerLike.facetRemover_removeIntegrations.selector
            )
        );
        vm.prank(facetRemover);
        controller.facetRemover_removeIntegrations(_ids(TWO_FACTOR_ID));
    }

    /**********************************************************************************************/
    /*** Helper Functions                                                                       ***/
    /**********************************************************************************************/

    function _assertRemoved(bytes32 id, bytes4 callSelector1, bytes4 callSelector2) internal view {
        IEnumerableIntegrations.Config memory config = controller.getConfig(id);

        assertEq(config.facet,        address(0));
        assertEq(config.wires.length, 0);

        IEnumerableIntegrations.Dispatch memory dispatch1 = controller.getDispatch(callSelector1);
        IEnumerableIntegrations.Dispatch memory dispatch2 = controller.getDispatch(callSelector2);

        assertEq(dispatch1.facet,            address(0));
        assertEq(dispatch1.delegateSelector, bytes4(0));
        assertEq(dispatch2.facet,            address(0));
        assertEq(dispatch2.delegateSelector, bytes4(0));
    }

    // Everything the controller exposes about its integrations, for all ids and selectors in use.
    function _controllerState() internal view returns (bytes memory) {
        bytes4[] memory callSelectors = new bytes4[](7);
        callSelectors[0] = IControllerLike.facetRemover_removeIntegrations.selector;
        callSelectors[1] = IControllerLike.self.selector;
        callSelectors[2] = IControllerLike.FACET_REMOVER_ROLE.selector;
        callSelectors[3] = IControllerLike.divideBy2.selector;
        callSelectors[4] = IControllerLike.multiplyBy2.selector;
        callSelectors[5] = IControllerLike.divideBy4.selector;
        callSelectors[6] = IControllerLike.multiplyBy4.selector;

        bytes32[] memory ids = new bytes32[](3);
        ids[0] = FACET_REMOVER_ID;
        ids[1] = TWO_FACTOR_ID;
        ids[2] = FOUR_FACTOR_ID;

        return abi.encode(
            controller.integrations(),
            controller.getConfigs(ids),
            controller.getDispatches(callSelectors)
        );
    }

    function _facetRemoverConfig() internal view returns (IEnumerableIntegrations.Config memory) {
        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](3);

        wires[0] = IEnumerableIntegrations.Wire(
            IControllerLike.facetRemover_removeIntegrations.selector,
            IFacetRemoverFacet.removeIntegrations.selector
        );

        wires[1] = IEnumerableIntegrations.Wire(
            IControllerLike.self.selector,
            IFacetRemoverFacet.self.selector
        );

        wires[2] = IEnumerableIntegrations.Wire(
            IControllerLike.FACET_REMOVER_ROLE.selector,
            IFacetRemoverFacet.FACET_REMOVER_ROLE.selector
        );

        return IEnumerableIntegrations.Config(facet, wires);
    }

    function _twoFactorConfig() internal returns (IEnumerableIntegrations.Config memory) {
        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](2);
        wires[0] = IEnumerableIntegrations.Wire(IControllerLike.divideBy2.selector,   MockFacet1.div.selector);
        wires[1] = IEnumerableIntegrations.Wire(IControllerLike.multiplyBy2.selector, MockFacet1.mul.selector);

        return IEnumerableIntegrations.Config(address(new MockFacet1()), wires);
    }

    function _fourFactorConfig() internal returns (IEnumerableIntegrations.Config memory) {
        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](2);
        wires[0] = IEnumerableIntegrations.Wire(IControllerLike.divideBy4.selector,   MockFacet2.div.selector);
        wires[1] = IEnumerableIntegrations.Wire(IControllerLike.multiplyBy4.selector, MockFacet2.mul.selector);

        return IEnumerableIntegrations.Config(address(new MockFacet2()), wires);
    }

    function _ids(bytes32 id) internal pure returns (bytes32[] memory ids) {
        ids    = new bytes32[](1);
        ids[0] = id;
    }

    function _ids(bytes32 id1, bytes32 id2) internal pure returns (bytes32[] memory ids) {
        ids    = new bytes32[](2);
        ids[0] = id1;
        ids[1] = id2;
    }

}
