// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IMidnightFacet } from "./IMidnightFacet.sol";
import { Market, Offer } from "./MidnightInterfaces.sol";

interface IMidnightController {

    function midnight_VERSION() external pure returns (string memory);

    function midnight_setMarketConfig(
        Market calldata market,
        uint16          maxBuyTick,
        uint16          minSellTick,
        uint16          minBuyYield,
        uint16          maxSellYield,
        uint16          maxContinuousFee,
        uint128         maxLossFactor,
        uint256         maxMakeOfferSize
    ) external;

    function midnight_setRatifierAuthorization(address ratifier, bool authorized) external;

    function midnight_setStrategy(address strategy, bool enabled) external;

    function midnight_setTakeBuffer(address buffer) external;

    function midnight_cancelOfferGroup(bytes32 group) external;

    function midnight_disableMake(bytes32 marketId) external;

    function midnight_disableStrategy(address strategy) external;

    function midnight_fundFill(
        bytes32 marketId,
        bool    buy,
        uint256 assets,
        uint256 units,
        uint256 pendingFee
    ) external;

    function midnight_buy(
        bytes32         marketId,
        Offer  calldata offer,
        bytes  calldata ratifierData,
        uint256         units,
        uint256         maxAssetsIn
    )
        external
        returns (uint256 assetsSpent);

    function midnight_redeem(bytes32 marketId, uint256 units, uint256 minAssetsOut)
        external
        returns (uint256 assetsWithdrawn);

    function midnight_sell(
        bytes32         marketId,
        Offer  calldata offer,
        bytes  calldata ratifierData,
        uint256         units,
        uint256         minAssetsOut
    )
        external
        returns (uint256 assetsReceived);

    function midnight_getBuyRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    function midnight_getMarketConfig(bytes32 marketId)
        external
        view
        returns (IMidnightFacet.MarketConfig memory config);

    function midnight_getRedeemRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    function midnight_getSellRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    function midnight_getStrategyBuyRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32 key);

    function midnight_getStrategySellRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32 key);

    function midnight_isCallbackAllowed(bytes32 marketId, address callback, bool buy)
        external
        view
        returns (bool allowed);

    function midnight_isStrategyEnabled(address strategy) external view returns (bool enabled);

    function midnight_midnight() external view returns (address);

    function midnight_takeBuffer() external view returns (address);

}
