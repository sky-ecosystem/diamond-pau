// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IFacet } from "../IFacet.sol";

/**
 * @title  IFacetRemoverFacet
 * @notice PAU facet that lets holders of `FACET_REMOVER_ROLE` remove other integrations (and with
 *         them their facets' selector dispatches) from the controller it is wired into, without
 *         holding the admin role. It can only remove: integrations are still added exclusively by
 *         the admin through `Controller.updateIntegrations`.
 */
interface IFacetRemoverFacet is IFacet {

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when an integration is removed.
     * @dev    Intentionally identical to `IEnumerableIntegrations.IntegrationRemoved`, so that a
     *         removal looks the same on the controller whichever path performed it.
     * @param  id Unique identifier of the removed integration.
     */
    event IntegrationRemoved(bytes32 indexed id);

    /**********************************************************************************************/
    /*** Interactive Functions                                                                  ***/
    /**********************************************************************************************/

    /**
     * @notice Removes integrations and their selector dispatches from the controller.
     * @dev    Reverts if the array is empty, if any id is not installed on the controller, or if
     *         any id is served by this facet (the facet cannot remove itself).
     * @param  ids Array of integration identifiers to remove.
     */
    function removeIntegrations(bytes32[] calldata ids) external;

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Role identifier for accounts authorized to remove integrations.
    function FACET_REMOVER_ROLE() external pure returns (bytes32);

    /// @notice Address of this facet (immutable). Readable while delegatecalled, where
    ///         `address(this)` is the controller, and used to refuse removing the integrations
    ///         served by this facet.
    function self() external view returns (address);

}
