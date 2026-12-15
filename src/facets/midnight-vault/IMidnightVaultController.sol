// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Market, Offer } from "../../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";

import { IMidnightVaultFacet } from "./IMidnightVaultFacet.sol";

interface IMidnightVaultController {

    function midnightVault_VERSION() external pure returns (string memory);

    function midnightVault_setMarketConfig(
        address                                  adapter,
        Market                          calldata market,
        IMidnightVaultFacet.MarketConfig calldata config
    ) external;

    function midnightVault_setSubRatifier(address adapter, address subRatifier, bool enabled)
        external;

    function midnightVault_setMaxRate(address adapter, uint256 maxRate) external;

    function midnightVault_take(
        address          adapter,
        Offer   calldata offer,
        bytes   calldata ratifierData,
        uint256          units,
        uint256          assetsBound
    ) external returns (uint256 assets);

    function midnightVault_withdrawToVault(address adapter, Market calldata market, uint256 assets)
        external;

    function midnightVault_ratifyOffer(
        address        adapter,
        address        subRatifier,
        Offer calldata offer,
        address        allowedTaker
    ) external returns (bytes32 root);

    function midnightVault_cancelOffer(address adapter, bytes32 group)
        external
        returns (uint256 refund);

    function midnightVault_midnight() external view returns (address);

    function midnightVault_adapterFactory() external view returns (address);

    function midnightVault_vaultFactory() external view returns (address);

    function midnightVault_getMarketConfig(address adapter, bytes32 marketId)
        external
        view
        returns (IMidnightVaultFacet.MarketConfig memory);

    function midnightVault_isSubRatifierEnabled(address adapter, address subRatifier)
        external
        view
        returns (bool);

    function midnightVault_getOffer(address adapter, bytes32 group)
        external
        view
        returns (IMidnightVaultFacet.MakerOffer memory);

    function midnightVault_getBuyRateLimitKey(address adapter, bytes32 marketId)
        external
        pure
        returns (bytes32);

    function midnightVault_getSellRateLimitKey(address adapter, bytes32 marketId)
        external
        pure
        returns (bytes32);

    function midnightVault_getWithdrawRateLimitKey(address adapter, bytes32 marketId)
        external
        pure
        returns (bytes32);

    function midnightVault_buyPriceCeiling(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        returns (uint256);

    function midnightVault_sellPriceFloor(address adapter, bytes32 marketId, uint256 ttm)
        external
        view
        returns (uint256);

}
