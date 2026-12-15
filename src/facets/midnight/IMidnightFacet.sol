// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { IFacet } from "../IFacet.sol";

import { Market, Offer } from "./MidnightInterfaces.sol";

/**
 * @title  IMidnightFacet
 * @notice PAU facet for lending through Morpho Midnight fixed-term markets as taker and maker.
 * @dev    The proxy only ever holds credit (lender units redeemable at par at maturity): it buys
 *         units from makers' sell offers, sells them back into makers' buy offers before maturity,
 *         and redeems them at par once repayments land. Every market is identified by its id, a
 *         hash committing to the full market config including the Midnight venue address.
 * @dev    As a maker the proxy rests its own signed offers. A fill reaches `fundFill` through the
 *         funding strategy named as the offer's callback. A strategy holds no role: the admin
 *         enables it with `setStrategy`, and it is onboarded per market and direction by its own
 *         rate limit key, so no standing token approval is needed.
 */
interface IMidnightFacet is IFacet {

    /**********************************************************************************************/
    /*** Structs                                                                                ***/
    /**********************************************************************************************/

    /**
     * @notice Governance limits for one Midnight market, taker and maker. Fits in three storage
     *         slots, with every field a take reads in the first.
     * @dev    `maxBuyTick == 0` disables entry. `minSellTick != 0` marks the market as onboarded
     *         and gates sell and redeem; it is an exit price floor and has to stay reachable
     *         (below par net of the settlement fee). The fee and loss guards only apply to entry.
     * @dev    Each leg is bounded twice, by an absolute price tick and by an implied yield, and
     *         the stricter of the two binds. The yield bounds are in basis points a year, simple
     *         interest over ACT/365, measured on the all-in cash flow: both the settlement fee
     *         and the continuous fee crystallized over the remaining term are inside the
     *         comparison. They tighten towards par as maturity approaches, so at maturity a sell
     *         only clears at par. `minBuyYield == 0` still bars paying above what a unit returns.
     * @dev    `maxMakeOfferSize` caps the loan token amount reported as `assets` for each maker
     *         fill, and `maxMakeOfferSize == 0` disables making. On a maker sell both sell rate
     *         limits are charged on the full balance swept to the proxy, which can include loan
     *         token the strategy already held. Maturity and loan token are copied from the
     *         `Market` that produced the id, and `toId` commits to every field, so neither can
     *         disagree with the market they describe. They are stored rather than read per fill
     *         because `toMarket` resolves the config from contract code.
     * @param  maxBuyTick       Highest offer tick a buy may pay.
     * @param  minSellTick      Lowest offer tick a sell may accept.
     * @param  minBuyYield      Lowest implied yield a buy may accept (basis points a year).
     * @param  maxSellYield     Highest implied yield a sell may give up (basis points a year).
     * @param  maxContinuousFee Highest market continuous fee a buy tolerates (centi-basis points
     *                          a year).
     * @param  maxLossFactor    Highest market loss factor a buy tolerates.
     * @param  maxMakeOfferSize Largest loan token amount a maker fill may report as `assets`.
     * @param  maturity         Market maturity, used to price the remaining term on a fill.
     * @param  loanToken        Market loan token, the asset a fill is funded in.
     */
    struct MarketConfig {
        uint16  maxBuyTick;
        uint16  minSellTick;
        uint16  minBuyYield;
        uint16  maxSellYield;
        uint16  maxContinuousFee;
        uint128 maxLossFactor;
        uint128 maxMakeOfferSize;
        uint64  maturity;
        address loanToken;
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
     * @notice Emitted when a fill of one of the proxy's resting offers is settled.
     * @param  marketId Identifier of the Midnight market.
     * @param  strategy Funding strategy, named as the offer's callback, that reported the fill.
     * @param  buy      True when the proxy was the buyer, in which case the loan token was sent.
     * @param  assets   Loan token sent to the strategy on a buy, or pulled from the strategy into
     *                  the proxy on a sell.
     * @param  units    Credit units the fill moves for the proxy.
     */
    event MidnightFillFunded(
        bytes32 indexed marketId,
        address indexed strategy,
        bool            buy,
        uint256         assets,
        uint256         units
    );

    /**
     * @notice Emitted when the Midnight freezer disables making on a market.
     * @param  marketId Identifier of the Midnight market.
     */
    event MidnightMakeDisabled(bytes32 indexed marketId);

    /**
     * @notice Emitted when the governance limits for a Midnight market are updated.
     * @param  marketId         Identifier of the Midnight market.
     * @param  loanToken        Market loan token, as committed to by the market id.
     * @param  maturity         Market maturity, as committed to by the market id.
     * @param  maxBuyTick       Highest offer tick a buy may pay.
     * @param  minSellTick      Lowest offer tick a sell may accept.
     * @param  minBuyYield      Lowest implied yield a buy may accept (basis points a year).
     * @param  maxSellYield     Highest implied yield a sell may give up (basis points a year).
     * @param  maxContinuousFee Highest market continuous fee a buy tolerates (centi-basis points
     *                          a year).
     * @param  maxLossFactor    Highest market loss factor a buy tolerates.
     * @param  maxMakeOfferSize Largest loan token amount a maker fill may report as `assets`;
     *                          zero disables making.
     */
    event MidnightMarketConfigSet(
        bytes32 indexed marketId,
        address         loanToken,
        uint256         maturity,
        uint16          maxBuyTick,
        uint16          minSellTick,
        uint16          minBuyYield,
        uint16          maxSellYield,
        uint16          maxContinuousFee,
        uint128         maxLossFactor,
        uint256         maxMakeOfferSize
    );

    /**
     * @notice Emitted when the proxy cancels one of its offer groups on Midnight.
     * @param  group Offer group consumed to its maximum.
     */
    event MidnightOfferGroupCancelled(bytes32 indexed group);

    /**
     * @notice Emitted when the proxy's ratifier authorization on Midnight is changed.
     * @dev    An authorized ratifier can act for the proxy across Midnight, so this is the loudest
     *         event the facet emits.
     * @param  ratifier   Address whose authorization changed.
     * @param  authorized Whether the address may now ratify the proxy's offers.
     */
    event MidnightRatifierAuthorizationSet(address indexed ratifier, bool authorized);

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
     * @notice Emitted when a funding strategy is enabled or disabled.
     * @param  strategy Funding strategy whose status changed.
     * @param  enabled  Whether the strategy may now settle fills.
     */
    event MidnightStrategySet(address indexed strategy, bool enabled);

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
     * @notice Cancels every resting offer in one of the proxy's offer groups.
     * @dev    Consumes the group to its maximum on Midnight, which is irreversible for that group:
     *         consumption only ever increases. Risk-reducing, so an allocator or the Midnight
     *         freezer can call it, and it is the only way to retire offers already published to
     *         the mempool.
     * @dev    Groups are operator-managed: any number and any id, per market or across markets.
     *         Retiring a group is permanent.
     * @dev    Callable by `ALLOCATOR_ROLE` or `MIDNIGHT_FREEZER_ROLE`. Any other caller reverts
     *         with `AccessControlUnauthorizedAccount` for `ALLOCATOR_ROLE`.
     * @param  group Offer group to consume.
     */
    function cancelOfferGroup(bytes32 group) external;

    /**
     * @notice Disables making on a Midnight market.
     * @dev    Sets `maxMakeOfferSize` to zero and changes nothing else. Reads nothing from
     *         Midnight and validates nothing, so it works on any id, configured or not, and
     *         repeating it only emits again. Every fill of an offer already published then
     *         reverts in `fundFill`. Only `DEFAULT_ADMIN_ROLE` can enable making again, through
     *         `setMarketConfig`.
     * @dev    Callable by `MIDNIGHT_FREEZER_ROLE` only. Any other caller reverts with
     *         `AccessControlUnauthorizedAccount` for `MIDNIGHT_FREEZER_ROLE`.
     * @param  marketId Identifier of the Midnight market.
     */
    function disableMake(bytes32 marketId) external;

    /**
     * @notice Disables a funding strategy on every market.
     * @dev    Sets the strategy's enabled flag to false and changes nothing else, so it works on
     *         any address and repeating it only emits again. Every `fundFill` call from the
     *         strategy then reverts, fills of offers already published included. Only
     *         `DEFAULT_ADMIN_ROLE` can enable it again, through `setStrategy`.
     * @dev    Callable by `MIDNIGHT_FREEZER_ROLE` only. Any other caller reverts with
     *         `AccessControlUnauthorizedAccount` for `MIDNIGHT_FREEZER_ROLE`.
     * @param  strategy Funding strategy to disable.
     */
    function disableStrategy(address strategy) external;

    /**
     * @notice Settles a fill of one of the proxy's resting offers, funding it when the proxy buys.
     * @dev    Called by the funding strategy named as the offer's callback, from inside Midnight's
     *         settlement. Carries no role on purpose: the first check is that the caller is a
     *         strategy enabled with `setStrategy`, and its own strategy key for the market and
     *         direction meters it, so an unset key reverts with `RateLimits/zero-maxAmount`
     *         before anything moves, and zeroing it offboards the strategy for offers already
     *         published.
     * @dev    On a buy the loan token is sent to the caller, which is what Midnight then pulls. The
     *         fill must clear the configured loss factor, meet the configured fee ceiling against
     *         the market's live continuous fee, and price at or below the stricter of the
     *         configured entry tick and entry yield, the yield priced at that live fee. On a sell
     *         Midnight has paid the proceeds to the caller, which approves the proxy for its whole
     *         loan-token balance. That balance must cover `assets`, must price at or above the
     *         stricter of the configured exit tick and exit yield, and is pulled into the proxy;
     *         the fill must also leave the proxy free of debt on the market, which is what stops
     *         an exit from opening a short.
     * @dev    In both directions `assets` must not exceed the market's `maxMakeOfferSize`, which
     *         caps each fill rather than an offer's total size.
     * @dev    `pendingFee` only ever tightens the exit bound. It is clamped to the fee the proxy's
     *         position actually carries, read back from the venue, so a caller cannot widen its own
     *         floor by overstating the lien it sheds.
     * @dev    A fill decreases two keys for its direction, the caller's strategy key first and then
     *         the per-market key it shares with the taker legs, by `assets` on a buy and by the
     *         caller's balance on a sell. Neither direction restores anything.
     * @param  marketId   Identifier of the Midnight market.
     * @param  buying     True when the proxy is the buyer, so the fill is an entry.
     * @param  assets     Loan token the settlement moves, as reported by the caller. On a sell it
     *                    is only a lower bound on the caller's balance, which is what is used.
     * @param  units      Credit units the fill moves for the proxy, as reported by the caller.
     * @param  pendingFee Pending fee the fill adds on a buy or sheds on a sell, as reported by the
     *                    caller. Used only on a sell, and only as far as the venue corroborates it.
     */
    function fundFill(
        bytes32 marketId,
        bool    buying,
        uint256 assets,
        uint256 units,
        uint256 pendingFee
    ) external;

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
     * @notice Sets the governance limits for a Midnight market, taker and maker.
     * @dev    Takes the whole `Market` rather than an id so that maturity and loan token are
     *         committed to by the id they are stored under and can never be passed loose. Every
     *         call writes every field, so a change to one bound restates `maxMakeOfferSize` too.
     * @dev    Reverts unless the market names the configured venue and its maturity fits in a
     *         `uint64`, `maxBuyTick` and `minSellTick` are within Midnight's tick range,
     *         `minSellTick` and `maxSellYield` are non-zero, `maxContinuousFee` is within
     *         Midnight's ceiling, `maxMakeOfferSize` is at most `type(uint128).max` (Midnight
     *         moves at most that much in one fill), and, checked last, the market exists on
     *         Midnight, so a mistyped or uncreated market fails in the spell. Also reverts while
     *         the take buffer is unset, since it approves the market's loan token on the take
     *         buffer. Setting `maxBuyTick` to zero blocks new entries while leaving exits open,
     *         and setting `maxMakeOfferSize` to zero disables making.
     * @param  market           Full market config; its id is derived here.
     * @param  maxBuyTick       Highest offer tick a buy may pay (fee-adjusted at call time).
     * @param  minSellTick      Lowest offer tick a sell may accept (fee-adjusted at call time).
     * @param  minBuyYield      Lowest implied yield a buy may accept (basis points a year).
     * @param  maxSellYield     Highest implied yield a sell may give up (basis points a year).
     * @param  maxContinuousFee Highest market continuous fee a buy tolerates (centi-basis points
     *                          a year).
     * @param  maxLossFactor    Highest market loss factor a buy tolerates (fraction of
     *                          `type(uint128).max`).
     * @param  maxMakeOfferSize Largest loan token amount a maker fill may report as `assets`;
     *                          zero disables making.
     */
    function setMarketConfig(
        Market calldata market,
        uint16          maxBuyTick,
        uint16          minSellTick,
        uint16          minBuyYield,
        uint16          maxSellYield,
        uint16          maxContinuousFee,
        uint128         maxLossFactor,
        uint256         maxMakeOfferSize
    ) external;

    /**
     * @notice Authorizes or de-authorizes a ratifier to ratify the proxy's resting offers.
     * @dev    Midnight requires the maker to have authorized the ratifier its offers name, so
     *         making cannot work without this. Midnight's authorization is not scoped to
     *         ratification: an authorized address can act for the proxy across the venue,
     *         including authorizing further addresses, so only an immutable contract that never
     *         calls Midnight outside a view may be named here. De-authorizing is the one switch
     *         that kills every resting offer at once, including offers already published.
     * @param  ratifier   Address to authorize or de-authorize.
     * @param  authorized Whether the address may ratify the proxy's offers.
     */
    function setRatifierAuthorization(address ratifier, bool authorized) external;

    /**
     * @notice Enables or disables a funding strategy on every market.
     * @dev    `fundFill` only accepts a caller enabled here, and `isCallbackAllowed` answers
     *         false for any other callback. Enabling does not onboard the strategy on a market:
     *         its strategy keys for that market still have to be set.
     * @param  strategy Funding strategy to enable or disable.
     * @param  enabled  Whether the strategy may settle fills.
     */
    function setStrategy(address strategy, bool enabled) external;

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

    /// @notice Role identifier for accounts that may disable making on a market with
    ///         `disableMake`, disable a strategy with `disableStrategy` and cancel an offer group
    ///         with `cancelOfferGroup`, and nothing else.
    function MIDNIGHT_FREEZER_ROLE() external pure returns (bytes32);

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
     * @return config   Configured limits. All-zero means not onboarded, and a zero
     *                  `maxMakeOfferSize` means making is disabled.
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
     * @notice Returns the derived maker buy rate limit key for one strategy on a Midnight market.
     * @param  strategy Funding strategy the key meters.
     * @param  marketId Identifier of the Midnight market.
     * @return key      Derived rate limit key.
     */
    function getStrategyBuyRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32 key);

    /**
     * @notice Returns the derived maker sell rate limit key for one strategy on a Midnight market.
     * @param  strategy Funding strategy the key meters.
     * @param  marketId Identifier of the Midnight market.
     * @return key      Derived rate limit key.
     */
    function getStrategySellRateLimitKey(address strategy, bytes32 marketId)
        external
        pure
        returns (bytes32 key);

    /**
     * @notice Returns whether an offer callback may settle fills in one direction on a market.
     * @dev    True only for a non-zero callback enabled with `setStrategy`, on a market with a
     *         non-zero `maxMakeOfferSize` whose strategy key and per-market key for that
     *         direction both have a non-zero `maxAmount`, and for a buy only while the market's
     *         `maxBuyTick` is non-zero. Reads the configured ceilings, not the capacity left, so a
     *         drained key still answers true.
     * @param  marketId Identifier of the Midnight market.
     * @param  callback Offer callback address.
     * @param  buying   True for a buy offer, whose fills reach the callback's `onBuy`.
     * @return allowed  Whether fills naming this callback in this direction can be funded.
     */
    function isCallbackAllowed(bytes32 marketId, address callback, bool buying)
        external
        view
        returns (bool allowed);

    /**
     * @notice Returns whether a funding strategy is enabled.
     * @param  strategy Funding strategy to look up.
     * @return enabled  Whether the strategy may settle fills.
     */
    function isStrategyEnabled(address strategy) external view returns (bool enabled);

    /**
     * @notice Returns the take buffer that buy, sell and redeem route the loan token through.
     * @return buffer Address of the take buffer, zero while unset.
     */
    function takeBuffer() external view returns (address buffer);

}
