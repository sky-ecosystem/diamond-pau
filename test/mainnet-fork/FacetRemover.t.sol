// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { ReentrancyGuard } from "../../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

import { IController }             from "../../src/interfaces/IController.sol";
import { IEnumerableIntegrations } from "../../src/interfaces/IEnumerableIntegrations.sol";

import { IFacet }                  from "../../src/facets/IFacet.sol";
import { IPSMController }          from "../../src/facets/psm/IPSMController.sol";
import { IUniswapV3Controller }    from "../../src/facets/uniswap-v3/IUniswapV3Controller.sol";
import { IWrapProxyETHController } from "../../src/facets/wrap-proxy-eth/IWrapProxyETHController.sol";

import { ForkTestBase } from "./ForkTestBase.t.sol";

abstract contract FacetRemover_TestBase is ForkTestBase {

    bytes32 internal constant FACET_REMOVER_ROLE = keccak256("FACET_REMOVER_ROLE");

    bytes32 internal constant FACET_REMOVER_ID  = "FACET_REMOVER_FACET";
    bytes32 internal constant PSM_ID            = "PSM_FACET";
    bytes32 internal constant UNISWAP_V3_ID     = "UNISWAP_V3_FACET";
    bytes32 internal constant WRAP_PROXY_ETH_ID = "WRAP_PROXY_ETH_FACET";

    address internal facetRemover = makeAddr("facetRemover");

    function setUp() public override {
        super.setUp();

        vm.prank(Ethereum.SPARK_PROXY);
        accessControls.grantRole(FACET_REMOVER_ROLE, facetRemover);
    }

    function _ids(bytes32 id) internal pure returns (bytes32[] memory ids) {
        ids    = new bytes32[](1);
        ids[0] = id;
    }

    // The version of the facet serving an installed integration, read from the facet itself so
    // that the tests do not depend on the version of other facets.
    function _facetVersion(bytes32 id) internal view returns (string memory) {
        return IFacet(mainnetController.getConfig(id).facet).VERSION();
    }

    // All integrations installed on the controller, except the facet remover itself.
    function _allOtherIntegrationIds() internal view returns (bytes32[] memory ids) {
        IEnumerableIntegrations.Integration[] memory integrations = mainnetController.integrations();

        ids = new bytes32[](integrations.length - 1);

        uint256 count = 0;

        for (uint256 i = 0; i < integrations.length; ++i) {
            if (integrations[i].id == FACET_REMOVER_ID) continue;

            ids[count++] = integrations[i].id;
        }

        assertEq(count, ids.length);
    }

}

contract MainnetController_FacetRemover_RemoveIntegrations_Tests is FacetRemover_TestBase {

    function test_removeIntegrations_reentrancy() external {
        _setControllerEntered();

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(_ids(UNISWAP_V3_ID));
    }

    function test_removeIntegrations_notFacetRemover() external {
        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            address(this),
            FACET_REMOVER_ROLE
        ));
        mainnetController.facetRemover_removeIntegrations(_ids(UNISWAP_V3_ID));

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            allocator,
            FACET_REMOVER_ROLE
        ));
        vm.prank(allocator);
        mainnetController.facetRemover_removeIntegrations(_ids(UNISWAP_V3_ID));

        vm.expectRevert(abi.encodeWithSignature(
            "AccessControlUnauthorizedAccount(address,bytes32)",
            Ethereum.SPARK_PROXY,
            FACET_REMOVER_ROLE
        ));
        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.facetRemover_removeIntegrations(_ids(UNISWAP_V3_ID));
    }

    function test_removeIntegrations_emptyArray() external {
        vm.expectRevert("FacetRemoverFacet/empty-array");
        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(new bytes32[](0));
    }

    function test_removeIntegrations_integrationNotFound() external {
        vm.expectRevert("FacetRemoverFacet/integration-not-found");
        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(_ids("UNKNOWN_FACET"));
    }

    function test_removeIntegrations_selfRemoval() external {
        vm.expectRevert("FacetRemoverFacet/self-removal");
        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(_ids(FACET_REMOVER_ID));
    }

    function test_removeIntegrations() external {
        uint256 integrationCount = mainnetController.integrations().length;

        assertEq(mainnetController.uniswapV3_VERSION(),    _facetVersion(UNISWAP_V3_ID));
        assertEq(mainnetController.wrapProxyETH_VERSION(), _facetVersion(WRAP_PROXY_ETH_ID));

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = UNISWAP_V3_ID;
        ids[1] = WRAP_PROXY_ETH_ID;

        vm.record();

        vm.expectEmit(address(mainnetController));
        emit IEnumerableIntegrations.IntegrationRemoved(UNISWAP_V3_ID);

        vm.expectEmit(address(mainnetController));
        emit IEnumerableIntegrations.IntegrationRemoved(WRAP_PROXY_ETH_ID);

        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(ids);

        _assertReentrancyGuardWrittenToTwice();

        assertEq(mainnetController.integrations().length, integrationCount - 2);

        assertEq(mainnetController.getConfig(UNISWAP_V3_ID).facet,            address(0));
        assertEq(mainnetController.getConfig(UNISWAP_V3_ID).wires.length,     0);
        assertEq(mainnetController.getConfig(WRAP_PROXY_ETH_ID).facet,        address(0));
        assertEq(mainnetController.getConfig(WRAP_PROXY_ETH_ID).wires.length, 0);

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            IUniswapV3Controller.uniswapV3_VERSION.selector
        ));
        mainnetController.uniswapV3_VERSION();

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            IWrapProxyETHController.wrapProxyETH_wrapAll.selector
        ));
        vm.prank(allocator);
        mainnetController.wrapProxyETH_wrapAll();

        // The other integrations are unaffected, including the facet remover itself.
        assertEq(mainnetController.psm_VERSION(),          _facetVersion(PSM_ID));
        assertEq(mainnetController.facetRemover_VERSION(), "1.0.0");

        // The admin can install the removed integrations again from the beacon.
        vm.prank(Ethereum.SPARK_PROXY);
        mainnetController.updateIntegrations(ids);

        assertEq(mainnetController.integrations().length, integrationCount);

        assertEq(mainnetController.uniswapV3_VERSION(),    _facetVersion(UNISWAP_V3_ID));
        assertEq(mainnetController.wrapProxyETH_VERSION(), _facetVersion(WRAP_PROXY_ETH_ID));
    }

    function test_removeIntegrations_allOtherIntegrations() external {
        bytes32[] memory ids = _allOtherIntegrationIds();

        vm.prank(facetRemover);
        mainnetController.facetRemover_removeIntegrations(ids);

        IEnumerableIntegrations.Integration[] memory integrations = mainnetController.integrations();

        assertEq(integrations.length, 1);
        assertEq(integrations[0].id,  FACET_REMOVER_ID);

        vm.expectRevert(abi.encodeWithSelector(
            IController.CallSelectorNotWired.selector,
            IPSMController.psm_VERSION.selector
        ));
        mainnetController.psm_VERSION();

        assertEq(mainnetController.facetRemover_VERSION(), "1.0.0");
    }

}
