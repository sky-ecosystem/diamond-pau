// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Market, Offer } from "../../lib/midnight/src/interfaces/IMidnight.sol";

// Minimal interfaces for the Morpho Vault V2 / MidnightAdapter contracts the Midnight fork tests
// call. They match morpho-org/vault-v2 @ 209a2f97, whose bytecode is deployed on mainnet (see
// specs/midnight-vault.md).

/// @dev keccak256("EIP712Domain(uint256 chainId,address verifyingContract)").
bytes32 constant EIP712_DOMAIN_TYPEHASH = 0x47e79534a245952e8b16893a336b85a3d9ea9fa8c573f3d803afb92a79469218;

interface IVaultV2Like {

    function isAllocator(address account) external view returns (bool);

    function previewDeposit(uint256 assets) external view returns (uint256 shares);

    function setCurator(address newCurator) external;

    function setIsSentinel(address account, bool isSentinel) external;

    function submit(bytes memory data) external;

    function setIsAllocator(address account, bool newIsAllocator) external;

    function addAdapter(address account) external;

    function increaseAbsoluteCap(bytes memory idData, uint256 newAbsoluteCap) external;

    function increaseRelativeCap(bytes memory idData, uint256 newRelativeCap) external;

    function setMaxRate(uint256 newMaxRate) external;

    function allocate(address adapter, bytes memory data, uint256 assets) external;

    function deallocate(address adapter, bytes memory data, uint256 assets) external;

    function setLiquidityAdapterAndData(address newLiquidityAdapter, bytes memory newLiquidityData) external;

}

interface IVaultV2FactoryLike {

    function isVaultV2(address account) external view returns (bool);

    function createVaultV2(address owner, address asset, bytes32 salt) external returns (address newVaultV2);

}

interface IMidnightAdapterLike {

    error NotAuthorized();

    function midnight() external view returns (address);

    function parentVault() external view returns (address);

    function realAssets() external view returns (uint256 assets);

    function ids(Market memory market) external view returns (bytes32[] memory);

    function submit(bytes calldata data) external;

    function increaseMaxTtm(uint256 newMaxTtm) external;

    function increaseMaxMarkets(uint256 newMaxMarkets) external;

    function increaseMaxNetSellRate(uint256 newMaxNetSellRate) external;

    function setIsSubRatifier(address subRatifier, bool newIsSubRatifier) external;

    function take(Offer memory offer, bytes calldata ratifierData, uint256 units, bytes calldata takerCallbackData)
        external returns (uint256 buyerAssets, uint256 sellerAssets);

    function setConsumed(bytes32 group, uint128 amount) external;

}

interface IMidnightAdapterFactoryLike {

    function midnight() external view returns (address);

    function isCreated(address account) external view returns (bool);

    function createMidnightAdapter(
        address          parentVault,
        uint256[] memory durations,
        address          enterGateFactory,
        bytes32          preSalt
    ) external returns (address);

}

interface IMidnightAdapterPriceRatifierV1Like {

    error Unauthorized();

    function DOMAIN_SEPARATOR() external view returns (bytes32);

    function isRootRatified(address maker, bytes32 root) external view returns (bool);

    function setIsRootRatified(address maker, bytes32 root, bool newIsRootRatified, address onBehalf)
        external returns (bytes32);

    function setIsRootRatifiedWithSig(
        address maker,
        bytes32 root,
        uint256 height,
        bool    newIsRootRatified,
        uint128 nonce,
        uint256 deadline,
        uint8   v,
        bytes32 r,
        bytes32 s
    ) external returns (bytes32);

}
