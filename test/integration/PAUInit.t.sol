// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Test } from "../../lib/forge-std/src/Test.sol";

import { Beacon }     from "../../src/Beacon.sol";
import { PAUFactory } from "../../src/PAUFactory.sol";

import { IController }             from "../../src/interfaces/IController.sol";
import { IEnumerableIntegrations } from "../../src/interfaces/IEnumerableIntegrations.sol";

import { PAUInit, PAUInstance } from "../../deploy/PAUInit.sol";

interface IAccessControlLike {

    function grantRole(bytes32 role, address account) external;

    function hasRole(bytes32 role, address account) external view returns (bool);

}

interface IALMProxyLike {

    function CONTROLLER() external view returns (bytes32);

}

interface IRateLimitsLike {

    function CONTROLLER() external view returns (bytes32);

}

interface IIntegrationsLike {

    function getConfig(bytes32 id) external view returns (IEnumerableIntegrations.Config memory);

    function integrations() external view returns (IEnumerableIntegrations.Integration[] memory);

}

// Minimal facet stand-in: registering an integration only requires the facet to have code.
contract MockFacet {}

/**
 * @notice Governance-proxy stand-in (PauseProxy / SubProxy) executing a spell action. PAUInit is
 *         internal-functions-only, so it inlines here and executes with this contract as
 *         `msg.sender` / `address(this)` — as it would in a delegatecalled spell. Deployed as the
 *         sole DEFAULT_ADMIN_ROLE holder on every component.
 */
contract GovernanceHarness {

    function initPAU(PAUInstance memory inst, bytes32[] memory integrationIds) external {
        PAUInit.init(inst, integrationIds);
    }

    function addAllocator(PAUInstance memory inst, address agent) external {
        PAUInit.addAllocator(inst, agent);
    }

    function addFacetRemover(PAUInstance memory inst, address facetRemover) external {
        PAUInit.addFacetRemover(inst, facetRemover);
    }

    function setIntegrations(PAUInstance memory inst, bytes32[] memory ids) external {
        PAUInit.setIntegrations(inst, ids);
    }

    function removeIntegrations(PAUInstance memory inst, bytes32[] memory ids) external {
        PAUInit.removeIntegrations(inst, ids);
    }

}

contract PAUInit_Integration_Tests is Test {

    bytes32 internal constant DEPLOYMENT_SALT = keccak256("PAU_INIT_INTEGRATION");

    bytes32 internal constant ALLOCATOR_ROLE     = keccak256("ALLOCATOR_ROLE");
    bytes32 internal constant CONTROLLER_ROLE    = keccak256("CONTROLLER");
    bytes32 internal constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 internal constant FACET_REMOVER_ROLE = keccak256("FACET_REMOVER_ROLE");

    GovernanceHarness internal governance;

    Beacon     internal beacon;
    PAUFactory internal factory;

    address internal beaconAdmin;

    // Monotonic source of unique call selectors so registrations never collide on the beacon's
    // global dispatch table.
    uint32 internal wireNonce;

    function setUp() external {
        governance  = new GovernanceHarness();
        beaconAdmin = makeAddr("beaconAdmin");
        beacon      = new Beacon(beaconAdmin);
        factory     = new PAUFactory(address(beacon));
    }

    /**********************************************************************************************/
    /*** Helpers                                                                                ***/
    /**********************************************************************************************/

    // Deploy a fresh stack owned solely by `admin`, WITHOUT the CONTROLLER grants — granting those
    // is exactly what PAUInit.init performs.
    function _deployStack(address admin) internal returns (PAUInstance memory inst) {
        inst.controller     = factory.deployPAU(admin, DEPLOYMENT_SALT);
        inst.accessControls = IController(inst.controller).accessControls();
        inst.almProxy       = IController(inst.controller).proxy();
        inst.rateLimits     = IController(inst.controller).rateLimits();
        inst.beacon         = address(beacon);
    }

    // Like `_deployStack`, but with an independent admin per component so individual admin sanity
    // checks in PAUInit.init can be exercised. The Controller's immutable wiring is unaffected.
    function _deployStackWithAdmins(
        address accessControlsAdmin,
        address almProxyAdmin,
        address rateLimitsAdmin
    )
        internal
        returns (PAUInstance memory inst)
    {
        inst.accessControls = factory.deployAccessControls(accessControlsAdmin, DEPLOYMENT_SALT);
        inst.almProxy       = factory.deployALMProxy(almProxyAdmin, DEPLOYMENT_SALT);
        inst.rateLimits     = factory.deployRateLimits(rateLimitsAdmin, DEPLOYMENT_SALT);
        inst.controller     = factory.deployController(inst.accessControls, inst.almProxy, inst.rateLimits, DEPLOYMENT_SALT);
        inst.beacon         = address(beacon);
    }

    function _controllerRoleGranted(address component, address controller)
        internal
        view
        returns (bool)
    {
        return IAccessControlLike(component).hasRole(
            IALMProxyLike(component).CONTROLLER(),
            controller
        );
    }

    // Register `id` on the beacon (as its admin) with a fresh mock facet and a unique wire, so the
    // Controller's updateIntegrations accepts it.
    function _registerIntegration(bytes32 id) internal {
        IEnumerableIntegrations.Wire[] memory wires = new IEnumerableIntegrations.Wire[](1);

        wires[0] = IEnumerableIntegrations.Wire(bytes4(++wireNonce), bytes4(bytes32(uint256(0xf))));

        IEnumerableIntegrations.Config memory config = IEnumerableIntegrations.Config({
            facet : address(new MockFacet()),
            wires : wires
        });

        vm.prank(beaconAdmin);
        beacon.setIntegration(id, config);
    }

    function _integrationSet(address controller, bytes32 id) internal view returns (bool) {
        address facet = IIntegrationsLike(controller).getConfig(id).facet;
        return
            facet != address(0) &&
            facet == IIntegrationsLike(address(beacon)).getConfig(id).facet;
    }

    /**********************************************************************************************/
    /*** Init Tests                                                                             ***/
    /**********************************************************************************************/

    function test_init_mismatchedAccessControls() external {
        PAUInstance memory inst = _deployStack(address(governance));

        inst.accessControls = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-access-controls-mismatch"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_mismatchedProxy() external {
        PAUInstance memory inst = _deployStack(address(governance));

        inst.almProxy = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-proxy-mismatch"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_mismatchedBeacon() external {
        PAUInstance memory inst = _deployStack(address(governance));

        inst.beacon = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-beacon-mismatch"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_mismatchedRateLimits() external {
        PAUInstance memory inst = _deployStack(address(governance));

        inst.rateLimits = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-rate-limits-mismatch"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_notAdmin() external {
        // Stack owned by someone else: the harness holds no admin anywhere.
        PAUInstance memory inst = _deployStack(makeAddr("otherAdmin"));

        vm.expectRevert(bytes("PAUInit/not-access-controls-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_notAlmProxyAdmin() external {
        // Admin on AccessControls but not on the ALMProxy: the second admin check must catch it.
        PAUInstance memory inst = _deployStackWithAdmins(
            address(governance),     // accessControls
            makeAddr("otherAdmin"),  // almProxy
            address(governance)      // rateLimits
        );

        vm.expectRevert(bytes("PAUInit/not-alm-proxy-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_notRateLimitsAdmin() external {
        // Admin on AccessControls and ALMProxy but not on RateLimits: the third admin check catches it.
        PAUInstance memory inst = _deployStackWithAdmins(
            address(governance),    // accessControls
            address(governance),    // almProxy
            makeAddr("otherAdmin")  // rateLimits
        );

        vm.expectRevert(bytes("PAUInit/not-rate-limits-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_accessControlsNotSoleAdmin() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Governance is admin, but a second DEFAULT_ADMIN_ROLE holder means it is not the *sole*
        // admin, so init must reject the stack.
        vm.prank(address(governance));
        IAccessControlLike(inst.accessControls).grantRole(DEFAULT_ADMIN_ROLE, makeAddr("secondAdmin"));

        vm.expectRevert(bytes("PAUInit/access-controls-not-sole-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_almProxyNotSoleAdmin() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Governance is admin, but a second DEFAULT_ADMIN_ROLE holder on the ALMProxy means it is
        // not the *sole* admin, so init must reject the stack.
        vm.prank(address(governance));
        IAccessControlLike(inst.almProxy).grantRole(DEFAULT_ADMIN_ROLE, makeAddr("secondAdmin"));

        vm.expectRevert(bytes("PAUInit/alm-proxy-not-sole-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_rateLimitsNotSoleAdmin() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Governance is admin, but a second DEFAULT_ADMIN_ROLE holder on the RateLimits means it is
        // not the *sole* admin, so init must reject the stack.
        vm.prank(address(governance));
        IAccessControlLike(inst.rateLimits).grantRole(DEFAULT_ADMIN_ROLE, makeAddr("secondAdmin"));

        vm.expectRevert(bytes("PAUInit/rate-limits-not-sole-admin"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_allocatorAgentsPresent() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Governance is the sole admin everywhere, but an allocator agent has already been granted
        // ALLOCATOR_ROLE on the AccessControls, so init must reject the stack.
        vm.prank(address(governance));
        IAccessControlLike(inst.accessControls).grantRole(ALLOCATOR_ROLE, makeAddr("allocatorAgent"));

        vm.expectRevert(bytes("PAUInit/allocators-present"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_facetRemoversPresent() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Governance is the sole admin everywhere, but an account has already been granted
        // FACET_REMOVER_ROLE on the AccessControls, so init must reject the stack.
        vm.prank(address(governance));
        IAccessControlLike(inst.accessControls).grantRole(FACET_REMOVER_ROLE, makeAddr("facetRemover"));

        vm.expectRevert(bytes("PAUInit/facet-removers-present"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_controllerPresentOnALMProxy() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.prank(address(governance));
        IAccessControlLike(inst.almProxy).grantRole(CONTROLLER_ROLE, makeAddr("controller"));

        vm.expectRevert(bytes("PAUInit/controller-present-on-alm-proxy"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_controllerPresentOnRateLimits() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.prank(address(governance));
        IAccessControlLike(inst.rateLimits).grantRole(CONTROLLER_ROLE, makeAddr("controller"));

        vm.expectRevert(bytes("PAUInit/controller-present-on-rate-limits"));
        governance.initPAU(inst, new bytes32[](0));
    }

    function test_init_wiresControllerRoles() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // Precondition: the Controller holds no CONTROLLER role yet.
        assertEq(_controllerRoleGranted(inst.almProxy,   inst.controller), false);
        assertEq(_controllerRoleGranted(inst.rateLimits, inst.controller), false);

        governance.initPAU(inst, new bytes32[](0));

        assertEq(_controllerRoleGranted(inst.almProxy,   inst.controller), true);
        assertEq(_controllerRoleGranted(inst.rateLimits, inst.controller), true);
    }

    function test_init_emptyIntegrationIds_skipsUpdate() external {
        PAUInstance memory inst = _deployStack(address(governance));

        // With no IDs, init must NOT reach updateIntegrations (the Controller reverts on an empty
        // array), so no integration ends up registered.
        vm.expectCall(
            inst.controller,
            abi.encodeWithSelector(IController.updateIntegrations.selector),
            0
        );

        governance.initPAU(inst, new bytes32[](0));

        assertEq(IIntegrationsLike(inst.controller).integrations().length, 0);
    }

    function test_init_nonEmptyIntegrationIds_syncsToController() external {
        PAUInstance memory inst = _deployStack(address(governance));

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = "INTEGRATION_1";
        ids[1] = "INTEGRATION_2";

        _registerIntegration(ids[0]);
        _registerIntegration(ids[1]);

        governance.initPAU(inst, ids);

        // Both the structural role wiring and the integration sync happen in one call.
        assertEq(_controllerRoleGranted(inst.almProxy,   inst.controller), true);
        assertEq(_controllerRoleGranted(inst.rateLimits, inst.controller), true);

        assertEq(_integrationSet(inst.controller, ids[0]), true);
        assertEq(_integrationSet(inst.controller, ids[1]), true);

        assertEq(IIntegrationsLike(inst.controller).integrations().length, 2);
    }

    /**********************************************************************************************/
    /*** Allocator Tests                                                                        ***/
    /**********************************************************************************************/

    function test_addAllocator_zeroAgent() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.expectRevert(bytes("PAUInit/agent-zero-address"));
        governance.addAllocator(inst, address(0));
    }

    function test_addAllocator_mismatchedAccessControls() external {
        PAUInstance memory inst = _deployStack(address(governance));
        // Point the instance at AccessControls the Controller was not wired to; the sanity check
        // must reject the stack before any role is granted.
        inst.accessControls = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-access-controls-mismatch"));
        governance.addAllocator(inst, makeAddr("agent"));
    }

    function test_addAllocator_grantsAllocatorRole() external {
        PAUInstance memory inst = _deployStack(address(governance));

        address agent = makeAddr("agent");

        assertEq(IAccessControlLike(inst.accessControls).hasRole(ALLOCATOR_ROLE, agent), false);

        governance.addAllocator(inst, agent);

        assertEq(IAccessControlLike(inst.accessControls).hasRole(ALLOCATOR_ROLE, agent), true);
    }

    /**********************************************************************************************/
    /*** Facet Remover Tests                                                                    ***/
    /**********************************************************************************************/

    function test_addFacetRemover_zeroFacetRemover() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.expectRevert(bytes("PAUInit/facet-remover-zero-address"));
        governance.addFacetRemover(inst, address(0));
    }

    function test_addFacetRemover_mismatchedAccessControls() external {
        PAUInstance memory inst = _deployStack(address(governance));
        // Point the instance at AccessControls the Controller was not wired to; the sanity check
        // must reject the stack before any role is granted.
        inst.accessControls = makeAddr("wrong");

        vm.expectRevert(bytes("PAUInit/controller-access-controls-mismatch"));
        governance.addFacetRemover(inst, makeAddr("facetRemover"));
    }

    function test_addFacetRemover_grantsFacetRemoverRole() external {
        PAUInstance memory inst = _deployStack(address(governance));

        address facetRemover = makeAddr("facetRemover");

        assertEq(IAccessControlLike(inst.accessControls).hasRole(FACET_REMOVER_ROLE, facetRemover), false);

        governance.addFacetRemover(inst, facetRemover);

        assertEq(IAccessControlLike(inst.accessControls).hasRole(FACET_REMOVER_ROLE, facetRemover), true);
    }

    /**********************************************************************************************/
    /*** setIntegrations Tests                                                                  ***/
    /**********************************************************************************************/

    function test_setIntegrations_emptyArray() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.expectRevert(IController.EmptyArray.selector);
        governance.setIntegrations(inst, new bytes32[](0));
    }

    function test_setIntegrations_unregisteredId() external {
        PAUInstance memory inst = _deployStack(address(governance));

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = "UNKNOWN";

        vm.expectRevert(
            abi.encodeWithSelector(IEnumerableIntegrations.IntegrationNotFound.selector, ids[0])
        );
        governance.setIntegrations(inst, ids);
    }

    function test_setIntegrations_notAdmin() external {
        // Stack owned by someone else: the harness holds no admin, so the Controller rejects it.
        PAUInstance memory inst = _deployStack(makeAddr("otherAdmin"));

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = "INTEGRATION_1";
        _registerIntegration(ids[0]);

        vm.expectRevert(
            abi.encodeWithSelector(IController.NotAdmin.selector, address(governance))
        );
        governance.setIntegrations(inst, ids);
    }

    function test_setIntegrations_syncsToController() external {
        PAUInstance memory inst = _deployStack(address(governance));

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = "INTEGRATION_1";
        ids[1] = "INTEGRATION_2";

        _registerIntegration(ids[0]);
        _registerIntegration(ids[1]);

        // Precondition: the Controller knows about neither integration.
        assertEq(_integrationSet(inst.controller, ids[0]), false);
        assertEq(_integrationSet(inst.controller, ids[1]), false);

        governance.setIntegrations(inst, ids);

        assertEq(_integrationSet(inst.controller, ids[0]), true);
        assertEq(_integrationSet(inst.controller, ids[1]), true);

        assertEq(IIntegrationsLike(inst.controller).integrations().length, 2);
    }

    /**********************************************************************************************/
    /*** removeIntegrations Tests                                                               ***/
    /**********************************************************************************************/

    function test_removeIntegrations_emptyArray() external {
        PAUInstance memory inst = _deployStack(address(governance));

        vm.expectRevert(IController.EmptyArray.selector);
        governance.removeIntegrations(inst, new bytes32[](0));
    }

    function test_removeIntegrations_unsetId() external {
        PAUInstance memory inst = _deployStack(address(governance));

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = "INTEGRATION_1";

        // Never synced to the Controller, so removal reverts.
        vm.expectRevert(
            abi.encodeWithSelector(IEnumerableIntegrations.IntegrationNotFound.selector, ids[0])
        );
        governance.removeIntegrations(inst, ids);
    }

    function test_removeIntegrations_notAdmin() external {
        PAUInstance memory inst = _deployStack(makeAddr("otherAdmin"));

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = "INTEGRATION_1";

        vm.expectRevert(
            abi.encodeWithSelector(IController.NotAdmin.selector, address(governance))
        );
        governance.removeIntegrations(inst, ids);
    }

    function test_removeIntegrations_removesFromController() external {
        PAUInstance memory inst = _deployStack(address(governance));

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = "INTEGRATION_1";
        ids[1] = "INTEGRATION_2";

        _registerIntegration(ids[0]);
        _registerIntegration(ids[1]);

        governance.setIntegrations(inst, ids);

        // Precondition: both integrations are synced to the Controller.
        assertEq(_integrationSet(inst.controller, ids[0]), true);
        assertEq(_integrationSet(inst.controller, ids[1]), true);

        assertEq(IIntegrationsLike(inst.controller).integrations().length, 2);

        // Remove only the first; the second must remain.
        bytes32[] memory toRemove = new bytes32[](1);
        toRemove[0] = ids[0];

        governance.removeIntegrations(inst, toRemove);

        assertEq(_integrationSet(inst.controller, ids[0]), false);
        assertEq(_integrationSet(inst.controller, ids[1]), true);

        assertEq(IIntegrationsLike(inst.controller).integrations().length, 1);
    }

}
