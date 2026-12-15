// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IFacet } from "../IFacet.sol";

import { Offer } from "./MidnightInterfaces.sol";

/**
 * @title  IMidnightFacet
 * @notice PAU facet for lending through Morpho Midnight fixed-term markets as a taker.
 * @dev    The proxy only ever holds credit (lender units redeemable at par at maturity): it buys
 *         units from makers' sell offers, sells them back into makers' buy offers before maturity,
 *         and redeems them at par once repayments land. Every market is identified by its id, a
 *         hash committing to the full market config including the Midnight venue address.
 */
interface IMidnightFacet is IFacet {

    /**********************************************************************************************/
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    /**
     * @notice Governance limits for one Midnight market. Fits in one storage slot.
     * @dev    `maxBuyTick == 0` disables entry. `minSellTick != 0` marks the market as onboarded
     *         and gates sell and redeem; it is an exit price floor and has to stay reachable
     *         (below par net of the settlement fee). The fee and loss guards only apply to entry.
     * @dev    Each leg is bounded twice, by an absolute price tick and by an implied yield, and
     *         the stricter of the two binds. The yield bounds are in basis points a year, simple
     *         interest over ACT/365, measured on the all-in cash flow: both the settlement fee
     *         and the continuous fee crystallized over the remaining term are inside the
     *         comparison. They tighten towards par as maturity approaches, so at maturity a sell
     *         only clears at par. `minBuyYield == 0` still bars paying above what a unit returns.
     */
    struct MarketConfig {
        uint16  maxBuyTick;
        uint16  minSellTick;
        uint16  minBuyYield;
        uint16  maxSellYield;
        uint16  maxContinuousFee;
        uint128 maxLossFactor;
    }

    /**********************************************************************************************/
    /*** Events                                                                                 ***/
    /**********************************************************************************************/

    /**
     * @notice Emitted when the proxy buys credit units from makers' sell offers.
     * @param  marketId    Identifier of the Midnight market.
     * @param  units       Total credit units bought.
     * @param  assetsSpent Loan token actually paid, fees included.
     */
    event MidnightBuy(bytes32 indexed marketId, uint256 units, uint256 assetsSpent);

    /**
     * @notice Emitted when the governance limits for a Midnight market are updated.
     * @param  marketId         Identifier of the Midnight market.
     * @param  maxBuyTick       Highest offer tick a buy may pay.
     * @param  minSellTick      Lowest offer tick a sell may accept.
     * @param  minBuyYield      Lowest implied yield a buy may accept (basis points a year).
     * @param  maxSellYield     Highest implied yield a sell may give up (basis points a year).
     * @param  maxContinuousFee Highest market continuous fee a buy tolerates (centi-basis points
     *                          a year).
     * @param  maxLossFactor    Highest market loss factor a buy tolerates.
     */
    event MidnightMarketConfigSet(
        bytes32 indexed marketId,
        uint16          maxBuyTick,
        uint16          minSellTick,
        uint16          minBuyYield,
        uint16          maxSellYield,
        uint16          maxContinuousFee,
        uint128         maxLossFactor
    );

    /**
     * @notice Emitted when the proxy redeems credit units at par from repayments.
     * @param  marketId        Identifier of the Midnight market.
     * @param  units           Credit units redeemed.
     * @param  assetsWithdrawn Loan token actually received.
     */
    event MidnightRedeem(bytes32 indexed marketId, uint256 units, uint256 assetsWithdrawn);

    /**
     * @notice Emitted when the proxy sells credit units into makers' buy offers.
     * @param  marketId       Identifier of the Midnight market.
     * @param  units          Total credit units sold.
     * @param  assetsReceived Loan token actually received, net of fees.
     */
    event MidnightSell(bytes32 indexed marketId, uint256 units, uint256 assetsReceived);

    /**
     * @notice Emitted when the take buffer is set.
     * @param  buffer Address of the take buffer.
     */
    event MidnightTakeBufferSet(address indexed buffer);

    /**********************************************************************************************/
    /*** Interactive Functions                                                                  ***/
    /**********************************************************************************************/

    /**
     * @notice Buys credit units by taking one maker's sell offer on a Midnight market.
     * @dev    The offer must name the configured Midnight venue, hash to `marketId`, be a sell
     *         offer whose price plus the settlement fee does not exceed the price for `maxBuyTick`,
     *         and clear `minBuyYield` once the settlement fee and the continuous fee for the
     *         remaining term are counted in. Reverts if the market's continuous fee or loss factor
     *         exceeds the configured tolerances, if the market has never been touched on
     *         Midnight, or while the take buffer is unset. Midnight pulls the payment from the take
     *         buffer, which then returns its whole balance to the proxy. The buy rate limit is
     *         decreased by the buffer's balance delta, which must equal the assets Midnight
     *         reports the buyer paid.
     * @param  marketId     Identifier of the Midnight market.
     * @param  offer        Maker's sell offer to take.
     * @param  ratifierData Opaque data forwarded to the maker's ratifier.
     * @param  units        Credit units to take from the offer; must be non-zero.
     * @param  maxAssetsIn  Upper bound on loan token spent; also the amount the proxy moves to the
     *                      take buffer for the duration of the call.
     * @return assetsSpent  Loan token actually paid, fees included.
     */
    function buy(
        bytes32         marketId,
        Offer  calldata offer,
        bytes  calldata ratifierData,
        uint256         units,
        uint256         maxAssetsIn
    )
        external
        returns (uint256 assetsSpent);

    /**
     * @notice Redeems credit units at par out of the market's repayments.
     * @dev    Units are capped at both the proxy's live credit and the market's withdrawable
     *         amount, so passing `type(uint256).max` redeems everything currently available.
     *         The market is resolved from the id on the configured Midnight venue. Reverts while
     *         the take buffer is unset. Midnight pays the take buffer, which then returns its
     *         whole balance to the proxy. The redeem rate limit is decreased by the buffer's
     *         balance delta; nothing is restored.
     * @param  marketId        Identifier of the Midnight market.
     * @param  units           Credit units to redeem before capping.
     * @param  minAssetsOut    Lower bound on loan token received.
     * @return assetsWithdrawn Loan token actually received.
     */
    function redeem(bytes32 marketId, uint256 units, uint256 minAssetsOut)
        external
        returns (uint256 assetsWithdrawn);

    /**
     * @notice Sells credit units by taking one maker's buy offer on a Midnight market.
     * @dev    The offer must name the configured Midnight venue, hash to `marketId`, be a buy
     *         offer whose price net of the settlement fee is at least the price for `minSellTick`,
     *         and give up no more than `maxSellYield` measured on those net proceeds.
     *         Units are capped at the proxy's live credit, and a position with none left to
     *         sell reverts, as does any sell while the take buffer is unset. Midnight pays the take
     *         buffer, which then returns its whole balance to the proxy. The sell rate limit is
     *         decreased by the buffer's balance delta, which must equal the assets Midnight
     *         reports the seller received; nothing is restored.
     * @param  marketId       Identifier of the Midnight market.
     * @param  offer          Maker's buy offer to take.
     * @param  ratifierData   Opaque data forwarded to the maker's ratifier.
     * @param  units          Credit units to take from the offer before capping; must be non-zero.
     * @param  minAssetsOut   Lower bound on loan token received.
     * @return assetsReceived Loan token actually received, net of fees.
     */
    function sell(
        bytes32         marketId,
        Offer  calldata offer,
        bytes  calldata ratifierData,
        uint256         units,
        uint256         minAssetsOut
    )
        external
        returns (uint256 assetsReceived);

    /**
     * @notice Sets the governance limits for a Midnight market.
     * @dev    Reverts unless `maxBuyTick` and `minSellTick` are within Midnight's tick range,
     *         `minSellTick` and `maxSellYield` are non-zero, and `maxContinuousFee` is within
     *         Midnight's ceiling. Setting `maxBuyTick` to zero blocks new entries while leaving
     *         exits open. Also reverts while the take buffer is unset or the market does not exist
     *         on Midnight, since it approves the market's loan token on the take buffer.
     * @param  marketId         Identifier of the Midnight market.
     * @param  maxBuyTick       Highest offer tick a buy may pay (fee-adjusted at call time).
     * @param  minSellTick      Lowest offer tick a sell may accept (fee-adjusted at call time).
     * @param  minBuyYield      Lowest implied yield a buy may accept (basis points a year).
     * @param  maxSellYield     Highest implied yield a sell may give up (basis points a year).
     * @param  maxContinuousFee Highest market continuous fee a buy tolerates (centi-basis points
     *                          a year).
     * @param  maxLossFactor    Highest market loss factor a buy tolerates (fraction of
     *                          `type(uint128).max`).
     */
    function setMarketConfig(
        bytes32 marketId,
        uint16  maxBuyTick,
        uint16  minSellTick,
        uint16  minBuyYield,
        uint16  maxSellYield,
        uint16  maxContinuousFee,
        uint128 maxLossFactor
    ) external;

    /**
     * @notice Sets the take buffer that buy, sell and redeem route the loan token through.
     * @dev    Reverts on the zero address and on a buffer whose `proxy()` is not the ALMProxy or
     *         whose `midnight()` is not the Midnight singleton. Loan tokens onboarded before a
     *         change are approved on the new buffer by calling its `approve` for each of them,
     *         or by onboarding again.
     * @param  buffer Address of the take buffer.
     */
    function setTakeBuffer(address buffer) external;

    /**********************************************************************************************/
    /*** Variables                                                                              ***/
    /**********************************************************************************************/

    /// @notice Address of the Midnight singleton entries are pinned to (immutable).
    function midnight() external view returns (address);

    /**********************************************************************************************/
    /*** View/Pure Functions                                                                    ***/
    /**********************************************************************************************/

    /**
     * @notice Returns the derived buy rate limit key for a Midnight market.
     * @param  marketId Identifier of the Midnight market.
     * @return key      Derived rate limit key.
     */
    function getBuyRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    /**
     * @notice Returns the governance limits configured for a Midnight market.
     * @param  marketId Identifier of the Midnight market.
     * @return config   Configured limits. All-zero means not onboarded.
     */
    function getMarketConfig(bytes32 marketId) external view returns (MarketConfig memory config);

    /**
     * @notice Returns the derived redeem rate limit key for a Midnight market.
     * @param  marketId Identifier of the Midnight market.
     * @return key      Derived rate limit key.
     */
    function getRedeemRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    /**
     * @notice Returns the derived sell rate limit key for a Midnight market.
     * @param  marketId Identifier of the Midnight market.
     * @return key      Derived rate limit key.
     */
    function getSellRateLimitKey(bytes32 marketId) external pure returns (bytes32 key);

    /**
     * @notice Returns the take buffer that buy, sell and redeem route the loan token through.
     * @return buffer Address of the take buffer, zero while unset.
     */
    function takeBuffer() external view returns (address buffer);

}
