// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { ReentrancyGuard } from "../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { Base } from "../../lib/spark-address-registry/src/Base.sol";

import { IController }             from "../../src/interfaces/IController.sol";
import { IEnumerableIntegrations } from "../../src/interfaces/IEnumerableIntegrations.sol";

import { IFacet }                   from "../../src/facets/IFacet.sol";
import { IAaveController }          from "../../src/facets/aave/IAaveController.sol";
import { IPSM3Controller }          from "../../src/facets/psm3/IPSM3Controller.sol";
import { ITransferAssetController } from "../../src/facets/transfer-asset/ITransferAssetController.sol";

import { ForkTestBase } from "./ForkTestBase.t.sol";

abstract contract FacetRemover_TestBase is ForkTestBase {

    bytes32 internal constant FACET_REMOVER_ROLE = keccak256("FACET_REMOVER_ROLE");

    bytes32 internal constant AAVE_ID           = "AAVE_FACET";
    bytes32 internal constant FACET_REMOVER_ID  = "FACET_REMOVER_FACET";
    bytes32 internal constant PSM3_ID           = "PSM3_FACET";
    bytes32 internal constant TRANSFER_ASSET_ID = "TRANSFER_ASSET_FACET";

    address internal facetRemover = makeAddr("facetRemover");

    function setUp() public override {
        super.setUp();

        vm.prank(Base.SPARK_EXECUTOR);
        accessControls.grantRole(FACET_REMOVER_ROLE, facetRemover);
    }

    function _ids(bytes32 id) internal pure returns (bytes32[] memory ids) {
        ids    = new bytes32[](1);
        ids[0] = id;
    }

    // The version of the facet serving an installed integration, read from the facet itself so
    // that the tests do not depend on the version of other facets.
    function _facetVersion(bytes32 id) internal view returns (string memory) {
        return IFacet(foreignController.getConfig(id).facet).VERSION();
    }

    // All integrations installed on the controller, except the facet remover itself.
    function _allOtherIntegrationIds() internal view returns (bytes32[] memory ids) {
        IEnumerableIntegrations.Integration[] memory integrations = foreignController.integrations();

        ids = new bytes32[](integrations.length - 1);

        uint256 count = 0;

        for (uint256 i = 0; i < integrations.length; ++i) {
            if (integrations[i].id == FACET_REMOVER_ID) continue;

            ids[count++] = integrations[i].id;
        }

        assertEq(count, ids.length);
    }

}

contract ForeignController_FacetRemover_RemoveIntegrations_Tests is FacetRemover_TestBase {

    function test_removeIntegrations_reentrancy() external {
        _setControllerEntered();

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(_ids(TRANSFER_ASSET_ID));
    }

    function test_removeIntegrations_notFacetRemover() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            FACET_REMOVER_ROLE
        ));
        foreignController.facetRemover_removeIntegrations(_ids(TRANSFER_ASSET_ID));

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            allocator,
            FACET_REMOVER_ROLE
        ));
        vm.prank(allocator);
        foreignController.facetRemover_removeIntegrations(_ids(TRANSFER_ASSET_ID));

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            Base.SPARK_EXECUTOR,
            FACET_REMOVER_ROLE
        ));
        vm.prank(Base.SPARK_EXECUTOR);
        foreignController.facetRemover_removeIntegrations(_ids(TRANSFER_ASSET_ID));
    }

    function test_removeIntegrations_emptyArray() external {
        vm.expectRevert("FacetRemoverFacet/empty-array");
        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(new bytes32[](0));
    }

    function test_removeIntegrations_integrationNotFound() external {
        vm.expectRevert("FacetRemoverFacet/integration-not-found");
        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(_ids("UNKNOWN_FACET"));
    }

    function test_removeIntegrations_selfRemoval() external {
        vm.expectRevert("FacetRemoverFacet/self-removal");
        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(_ids(FACET_REMOVER_ID));
    }

    function test_removeIntegrations() external {
        uint256 integrationCount = foreignController.integrations().length;

        assertEq(foreignController.psm3_VERSION(),          _facetVersion(PSM3_ID));
        assertEq(foreignController.transferAsset_VERSION(), _facetVersion(TRANSFER_ASSET_ID));

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = PSM3_ID;
        ids[1] = TRANSFER_ASSET_ID;

        vm.record();

        vm.expectEmit(address(foreignController));
        emit IEnumerableIntegrations.IntegrationRemoved(PSM3_ID);

        vm.expectEmit(address(foreignController));
        emit IEnumerableIntegrations.IntegrationRemoved(TRANSFER_ASSET_ID);

        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(ids);

        _assertReentrancyGuardWrittenToTwice();

        assertEq(foreignController.integrations().length, integrationCount - 2);

        assertEq(foreignController.getConfig(PSM3_ID).facet,                  address(0));
        assertEq(foreignController.getConfig(PSM3_ID).wires.length,           0);
        assertEq(foreignController.getConfig(TRANSFER_ASSET_ID).facet,        address(0));
        assertEq(foreignController.getConfig(TRANSFER_ASSET_ID).wires.length, 0);

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            IPSM3Controller.psm3_VERSION.selector
        ));
        foreignController.psm3_VERSION();

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            ITransferAssetController.transferAsset_transfer.selector
        ));
        vm.prank(allocator);
        foreignController.transferAsset_transfer(Base.USDC, makeAddr("receiver"), 1e6);

        // The other integrations are unaffected, including the facet remover itself.
        assertEq(foreignController.aave_VERSION(),         _facetVersion(AAVE_ID));
        assertEq(foreignController.facetRemover_VERSION(), "1.0.0");

        // The admin can install the removed integrations again from the beacon.
        vm.prank(Base.SPARK_EXECUTOR);
        foreignController.updateIntegrations(ids);

        assertEq(foreignController.integrations().length, integrationCount);

        assertEq(foreignController.psm3_VERSION(),          _facetVersion(PSM3_ID));
        assertEq(foreignController.transferAsset_VERSION(), _facetVersion(TRANSFER_ASSET_ID));
    }

    function test_removeIntegrations_allOtherIntegrations() external {
        bytes32[] memory ids = _allOtherIntegrationIds();

        vm.prank(facetRemover);
        foreignController.facetRemover_removeIntegrations(ids);

        IEnumerableIntegrations.Integration[] memory integrations = foreignController.integrations();

        assertEq(integrations.length, 1);
        assertEq(integrations[0].id,  FACET_REMOVER_ID);

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            IAaveController.aave_VERSION.selector
        ));
        foreignController.aave_VERSION();

        assertEq(foreignController.facetRemover_VERSION(), "1.0.0");
    }

}
