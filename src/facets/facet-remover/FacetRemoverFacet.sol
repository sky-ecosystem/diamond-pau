// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import {
    EnumerableSet
} from "../../../lib/openzeppelin-contracts/contracts/utils/structs/EnumerableSet.sol";

import { IEnumerableIntegrations } from "../../interfaces/IEnumerableIntegrations.sol";

import { IFacet } from "../IFacet.sol";

import { Facet } from "../Facet.sol";

import { IFacetRemoverFacet } from "./IFacetRemoverFacet.sol";

contract FacetRemoverFacet is IFacetRemoverFacet, Facet {

    using EnumerableSet for EnumerableSet.Bytes32Set;

    /**********************************************************************************************/
    /*** Controller Storage Domain                                                              ***/
    /**********************************************************************************************/

    // NOTE: This is the Controller's own storage domain (erc7201:sky.pau.storage.Controller), not
    //       a domain owned by this facet. The struct layout and the location MUST stay identical
    //       to `Controller.ControllerStorage` and `Controller.CONTROLLER_STORAGE_LOCATION`.
    struct ControllerStorage {
        EnumerableSet.Bytes32Set integrationIds;
        mapping (bytes32 integrationId => IEnumerableIntegrations.Config config)     configs;
        mapping (bytes4  callSelector  => IEnumerableIntegrations.Dispatch dispatch) dispatches;
    }

    // keccak256(abi.encode(uint256(keccak256("sky.pau.storage.Controller")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant CONTROLLER_STORAGE_LOCATION =
        0xee25394e09bdf9f095ffaf6289395c59de06e33ff54692b0774d5012253c4d00;

    function _getControllerStorage() internal pure returns (ControllerStorage storage $) {
        assembly {
            $.slot := CONTROLLER_STORAGE_LOCATION
        }
    }

    /**********************************************************************************************/
    /*** Constants                                                                              ***/
    /**********************************************************************************************/

    /// @inheritdoc IFacetRemoverFacet
    bytes32 public constant override FACET_REMOVER_ROLE = keccak256("FACET_REMOVER_ROLE");

    /// @inheritdoc IFacet
    string public constant override VERSION = "1.0.0";

    /**********************************************************************************************/
    /*** Declarations                                                                           ***/
    /**********************************************************************************************/

    // Address of this facet, readable while delegatecalled (where `address(this)` is the
    // controller). Used to refuse removing the integrations served by this facet.
    address internal immutable _self;

    /**********************************************************************************************/
    /*** Constructor                                                                            ***/
    /**********************************************************************************************/

    constructor() {
        _self = address(this);
    }

    /**********************************************************************************************/
    /*** External Interactive Facet Remover Functions                                           ***/
    /**********************************************************************************************/

    /// @inheritdoc IFacetRemoverFacet
    function removeIntegrations(bytes32[] calldata ids)
        external
        override
        nonReentrant
        onlyRole(FACET_REMOVER_ROLE)
    {
        require(ids.length > 0, "FacetRemoverFacet/empty-array");

        ControllerStorage storage $ = _getControllerStorage();

        for (uint256 i = 0; i < ids.length; ++i) {
            bytes32 id = ids[i];

            require($.integrationIds.remove(id),  "FacetRemoverFacet/integration-not-found");
            require($.configs[id].facet != _self, "FacetRemoverFacet/self-removal");

            _deleteConfigAndDispatches(id);

            emit IntegrationRemoved(id);
        }
    }

    /**********************************************************************************************/
    /*** Internal Interactive Functions                                                         ***/
    /**********************************************************************************************/

    // NOTE: Must stay equivalent to `Controller._deleteConfigAndDispatches`.
    function _deleteConfigAndDispatches(bytes32 integrationId) internal {
        ControllerStorage              storage $     = _getControllerStorage();
        IEnumerableIntegrations.Wire[] storage wires = $.configs[integrationId].wires;

        for (uint256 i = wires.length; i > 0;) {
            delete $.dispatches[wires[--i].callSelector];
            wires.pop();
        }

        delete $.configs[integrationId];
    }

}
