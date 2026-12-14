// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

interface IFacetRemoverController {

    function facetRemover_VERSION() external pure returns (string memory);

    function facetRemover_FACET_REMOVER_ROLE() external pure returns (bytes32);

    function facetRemover_self() external view returns (address);

    function facetRemover_removeIntegrations(bytes32[] calldata ids) external;

}
