# Threat Model

This document outlines the threat model for PAU, including attack vectors, trust assumptions, and mitigations.

## Actors and Trust Levels

| Actor                                 | Trust Level   | Description                                                                                                                                                                                                                                                                              |
| ------------------------------------- | ------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Governance** (`DEFAULT_ADMIN_ROLE`) | Fully trusted | Controls all admin functions, can upgrade controllers, set rate limits                                                                                                                                                                                                                   |
| **Allocator** (`ALLOCATOR_ROLE`)      | **Untrusted** | Assumed to be potentially compromised at any time                                                                                                                                                                                                                                        |
| **Allocator role admin**              | Trusted       | Whichever role governance sets as the admin of `ALLOCATOR_ROLE` via `accessControls.setRoleAdmin`. Can grant and revoke `ALLOCATOR_ROLE`, including emergency revocation of compromised allocators. Typically delegated to a custom module that enforces a specific grant/revoke policy. |
| **Midnight freezer** (`MIDNIGHT_FREEZER_ROLE`) | **Assumed compromisable** | Held by the incident freezer key. Reaches exactly three levers, `disableMake(marketId)`, `disableStrategy(strategy)` and `cancelOfferGroup`: it can halt maker mode on any market, and disable it again after each admin re-enable, but cannot enable or raise `maxMakeOfferSize` or move value. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can also disable a strategy on every market with `disableStrategy(strategy)`, which can only turn it off; only the admin can enable it again, with `setStrategy`. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can also cancel an offer group, which retires the group permanently. It cannot un-cancel a group. Its role admin is `DEFAULT_ADMIN_ROLE` unless governance calls `setRoleAdmin`, so revoking it is a governance action. |
| **External Protocols**                | Varies        | Trust depends on specific integration (see Protocol Trust section)                                                                                                                                                                                                                       |

---

## Core Assumption: 1:1 Asset Parity

**Assumption:** All stablecoin assets that share an underlying peg are treated as 1:1 with each other (USDC = USDT = DAI = USDS).

**Implication:** No price oracles are used for stablecoin swaps within the system.

**Risk:** If assets depeg significantly, the 1:1 assumption breaks down. This is an accepted protocol risk that should be monitored operationally.

---

## Primary Threat: Compromised Allocator

The system is designed with the assumption that an actor with `ALLOCATOR_ROLE` can be fully compromised by a malicious actor. This is the primary threat the architecture defends against.

### Attack Vectors

| Attack                                   | Mitigation                                                                 |
| ---------------------------------------- | -------------------------------------------------------------------------- |
| **Unauthorized fund transfer**           | Funds can only move to whitelisted addresses; rate limits bound exposure   |
| **Excessive slippage attacks**           | `maxSlippage` parameters enforce minimum acceptable returns                |
| **Rate limit exhaustion**                | Rate limits regenerate over time; bounded maximum exposure                 |
| **Interaction with malicious contracts** | Rate limit keys act as whitelist - only configured integrations work       |
| **DOS attacks**                          | Accepted risk; recovery procedures documented in `Attacks.t.sol`           |
| **Gas griefing**                         | Accepted risk; economic impact is minimal compared to rate-limited capital |

### Design Principles

1. **Value cannot leave the system** - All operations must keep funds within the PAU system of contracts
    - Exception: Asynchronous integrations (e.g., BUIDL, Ethena) where funds go to whitelisted addresses
    - Exception: Morpho Midnight maker mode, where both legs transit loan tokens through an
      immutable funding strategy, a periphery contract deployed from outside this repository that
      adds no balance of its own: on a sell `fundFill` pulls the strategy's whole balance into the
      proxy, and on a buy the singleton pulls what the strategy was sent inside the same `take`,
      and a leftover or a donation stays in the strategy until anyone calls `rescue`, which
      sweeps it to the proxy

2. **Losses bounded by rate limits** - Any single attack is limited to the current rate limit capacity
    - Morpho Midnight maker fills are metered through `fundFill` in both directions, on the
      calling strategy's own per-market, per-direction key and then on the same per-direction
      market keys taker traffic spends, and no leg on either side restores. The fill still happens
      in a third party's transaction, so a maker fill that exceeds a key reverts the taker rather
      than us; the price bounds `fundFill` enforces per fill and the revocation levers that act on
      published offers, the ratifier's `freeze()` first, are what bound the rest

3. **Allocator role admin can halt attacks** - The admin of `ALLOCATOR_ROLE` can revoke a compromised allocator within the rate limit window

4. **No trust in allocator input** - All allocator-provided parameters are validated against on-chain constraints

---

## Rate Limits as Security Boundary

Rate limits serve as the primary security boundary against compromised allocators.

### How Rate Limits Protect

- **Immediate attack capacity** = `lastAmount` plus accumulation since `lastUpdated` (current available limit)
- **Maximum attack capacity** = `maxAmount` (rate limit ceiling)
- **Recovery rate** = `slope` (tokens per second regeneration)

### Rate Limit Key Whitelisting

Rate limit keys (hash of function identifier + address) act as an implicit whitelist:

- Only governance-configured integrations have valid rate limit keys
- Attempting to use unconfigured addresses will revert
- Provides protection against interaction with malicious contracts

---

## Protocol Trust Matrix

### Fully Trusted

| Protocol                  | Trust Reason                         |
| ------------------------- | ------------------------------------ |
| **Sky Allocation System** | Core protocol, governance controlled |
| **PSM**                   | Core protocol, immutable             |

### Trusted with Caveats

| Protocol      | Caveat                                                                                                                                                                                                                                          |
| ------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Ethena**    | Delegated signer can be set by allocator; Ethena's off-chain validation trusted                                                                                                                                                                 |
| **EtherFi**   | Withdrawal requests can be invalidated (and revalidated) by admin                                                                                                                                                                               |
| **OTC Desks** | Assumed to complete trades; max loss bounded by single swap amount                                                                                                                                                                              |
| **Maple**     | Permissioned pools with slower dynamics                                                                                                                                                                                                         |
| **Aave V4**   | All spoke/hub contracts are proxies upgradeable by Aave governance; withdrawals blockable via reserve pause or hub-side spoke halt/deactivation; hub reinvestment controller can deploy idle liquidity, reducing immediately withdrawable funds |
| **Morpho Midnight** | Singleton is immutable and holds no admin over positions, but its `configurator` appoints a `feeSetter` who can move any market's settlement and continuous fees within hard-coded ceilings; lender losses are socialized through a monotone `lossFactor`; redemption is first come first served out of a shared repayment pool; makers' offer callbacks execute inside the proxy's own `take` |
| **Swap**      | There is no explicit ACL check for `SwapAssetFacet.completeSwap` so it can be called by any account that is enabled as a counterpart for a swap direction, via rate limits.                                                                     |

### External Protocol Risks

| Protocol            | Risk                                                                                                                                          | Mitigation                                                                                                                                                                                                     |
| ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **ERC-4626 Vaults** | Rounding/donation attacks                                                                                                                     | Require burned shares; maxExchangeRate mechanism                                                                                                                                                               |
| **Curve Pools**     | Unseeded pool manipulation                                                                                                                    | Require pools to be seeded before whitelisting                                                                                                                                                                 |
| **CCTP**            | Bridge delays                                                                                                                                 | Operational consideration only                                                                                                                                                                                 |
| **Aave V4**         | Socialized bad debt (hub deficit) never marks down supplier share price; loss surfaces as exit-liquidity shortfall for the last suppliers out | Deposits revert while `getAssetDeficitRay` exceeds the per-Hub-asset tolerance, which defaults to zero and is governance-set; hub liquidity vs. position size monitored operationally                          |
| **Aave V4**         | Spoke remaps a reserve's `underlying`, `hub` or `assetId`                                                                                     | Deposit rate-limit key embeds all three, so any remap invalidates the configured budget; withdrawals are deliberately unaffected (they key only on `(spoke, reserveId)`), so exits are never wedged by a remap |
| **Aave V4**         | Credited position short of supplied amount (rounding/misreport)                                                                               | Position delta measured on-chain and enforced against per-market `maxSlippage` floor                                                                                                                           |
| **Morpho Midnight** | Maker callback runs inside the proxy's `take`, may move market state (take, withdraw, authorize, repay, liquidate a third borrower) and may send loan token to the proxy or the take buffer mid-fill | Reentrancy guard held for the whole call; the proxy grants Midnight no approval: Midnight pulls a buy's payment from the take buffer, whose `onBuy` consents only to takes by the proxy, and every buy, sell and redeem returns the buffer's whole balance to the proxy, so its standing maximum allowances to the proxy and Midnight expose none of the proxy's funds between calls; spend and proceeds are measured on the buffer and must equal the `buyerAssets` or `sellerAssets` the take reports, so loan token pushed into the proxy mid-fill is not counted and a donation to the buffer mid-fill reverts the take; exact credit-delta, zero-debt and `maxAssetsIn` post-checks unwind any take whose outcome differs from the fill requested |
| **Morpho Midnight** | Socialized bad debt (`lossFactor`) writes down every lender's credit, including mid-transaction                                               | Entry gated by per-market `maxLossFactor` (default zero); sell sizes capped at live credit so a write-down can never leave the proxy in debt; exits never blocked                                               |
| **Morpho Midnight** | Sell offer naming the ALMProxy as proceeds receiver would charge the buy limit for assets that come straight back to the proxy                | `receiverIfMakerIsSeller != proxy` enforced on every buy leg                                                                                                                                                   |
| **Morpho Midnight** | Fee setter raises settlement or continuous fee between configuration and trade                                                                | Price bounds are fee-adjusted at call time and fail closed; continuous fee gated on entry by `maxContinuousFee`; both fees sit inside the implied-yield bounds, the entry ceiling off the market's live rate and the exit floor off the lien the position itself carries, so neither bound goes stale when the fee moves and a later rise cannot pull the floor below the configured policy, though within hours of maturity the sell floor plus the fee can exceed par and wedge `sell` until the fee falls or `maxSellYield` widens (`redeem` is unaffected); exits unaffected by fee gates                                                                  |
| **Morpho Midnight** | Rogue allocator sells credit into a maker's buy offer at a deep discount while a par exit is available, handing the difference to the maker. Per-call `minAssetsOut` is no defence: the caller chooses it | Governance `maxSellYield` caps the implied yield an exit may give up for the term actually left, and `minSellTick` floors the absolute price. The yield-implied price floor converges on par as maturity approaches, so a post-maturity dump is refused outright and the exit is `redeem`. Sizing is still capped by `LIMIT_MIDNIGHT_SELL` |
| **Morpho Midnight** | Rogue allocator enters at a price whose yield does not compensate for the term, or above what a unit returns net of the continuous fee | Governance `minBuyYield` bounds the all-in entry price in rate terms and `maxBuyTick` bounds it absolutely; a zero `minBuyYield` still refuses any price above the unit's payoff |
| **Morpho Midnight** | Fee claimer withdraws accrued continuous fee out of a market's repayment pool, competing with lenders for `withdrawable`                       | Redemption units are capped at live `withdrawable` and bounded by `minAssetsOut`; the claim is a timing cost on redemption, not a write-down (credit is untouched); the sell path remains the exit           |
| **Morpho Midnight** | Offer market from calldata names a different venue or market than governance onboarded                                                       | Every call is pinned to the immutable singleton; each offer's market must hash to the governance-supplied `marketId`, which commits to venue, loan token, maturity, collateral tiers and gates; keys are salted by that id only |
| **Morpho Midnight** (maker) | Authorizing a ratifier on the singleton is a blanket grant: the same `isAuthorized` mapping that permits ratification also permits `withdraw`, `repay`, `supplyCollateral`, `withdrawCollateral`, `setConsumed` and `setIsAuthorized` on the proxy's behalf. Upstream has no narrower grant | Only a purpose-built, immutable, non-upgradeable contract is ever granted it, which must be verified by opcode scan to contain no code-borrowing, self-destruction or arbitrary-call surface. That scan is a **deployment precondition on the authorizing spell**: the ratifier ships from the periphery repository, so this repository cannot run it. What it does assert: the controller's own view of the singleton declares no collateral, borrow, liquidate or flash-loan entry point, so no other contract in the system can perform the permitted operations even if authorized, and the fork suite asserts `isAuthorized[proxy][x]` holds for exactly one address. Revocable in one admin transaction, which also kills every resting offer, but the grant permits `setIsAuthorized`, so a revoke clears only the address it names: alert on `SetIsAuthorized` with `onBehalf` equal to the proxy and revoke every entry it reports |
| **Morpho Midnight** (maker) | The exit leg executes in a third party's transaction with no caller of ours, so no take-side post-check applies to it (`fundFill` measures the strategy's balance instead), and no test in this repository can exercise the policy that bounds it | The ratifier is the sole gate and is consulted on every fill, reading policy live from facet storage rather than from anything signed, and is verified against that policy in the periphery repository; `receiverIfMakerIsSeller` must be the offer's callback strategy, and `fundFill` pulls the strategy's whole balance into the proxy, refusing a fill whose balance is below the reported `assets`, so proceeds cannot be redirected. The exit is not left to the ratifier: `onSell` reaches `fundFill`, which prices the fill against `maxSellYield` and `minSellTick` on the reported `assets`, debits the strategy and market sell keys by the measured proceeds, and requires the position to hold zero debt afterwards, so a fill can shed credit but never open a short |
| **Morpho Midnight** (maker) | `fundFill` has no role gate and is reachable directly from any address, since it must be callable from inside the singleton's `onBuy` and `onSell` | The caller must be a strategy the admin enabled with `setStrategy`, checked first (`MidnightFacet/strategy-not-enabled`), and its own `LIMIT_MIDNIGHT_STRATEGY_BUY` or `LIMIT_MIDNIGHT_STRATEGY_SELL` key for that market is the size limit, so a caller with no key for the market and direction reverts in the rate limits before anything moves, and zeroing the key offboards it for offers already published; the strategy key and then the market key for the direction are debited before any transfer; on an entry `assets * WAD <= units * tickBound`, then `assets * WAD <= units * yieldBound` with the yield bound priced at the live continuous fee, and on an exit the strategy's balance must cover `assets`, then `assets * WAD >= units * tickBound` and `assets * WAD >= units * yieldBound` on the reported amount, so a balance already in the strategy counts toward the sell keys and is pulled with the proceeds but never relaxes the price floors, the bounds from the `_buyBounds` and `_sellBounds` helpers the taker legs use, each cross-multiplied so no rounding widens it; live `lossFactor`, live continuous fee and make-enabled checks on an entry, a zero-debt post-condition on an exit; the entry transfer pays `msg.sender` only and the exit pull only moves funds into the proxy, so an unauthorized caller can never direct funds elsewhere. An enabled, keyed strategy can still report a fill that never happened: an entry pays it out, bounded by the remaining strategy and market buy keys rather than by the price bound, since the caller picks `units`; an exit restores nothing, must hand over at least the `assets` it reports, and only burns the sell keys, so it cannot manufacture entry room. `maxMakeOfferSize` caps each such call and the buy keys and their slopes are the cumulative bound. Neither `cancelOfferGroup` nor the ratifier's `freeze()` reaches such a call; `disableStrategy` ends it for that strategy on every market, since the enabled flag is `fundFill`'s first check, zeroing the strategy's keys ends it for that strategy on that market and direction, and zeroing `maxMakeOfferSize` ends it for every strategy on the market, since that is `fundFill`'s first market check; strategies are therefore trusted code held to the conformance rules in the integration doc. A strategy key at `type(uint256).max` is unlimited by design and still counts as onboarded, which leaves `maxMakeOfferSize` per fill and the market key as the bound. The market buy key is kept finite, the intended configuration: unlimited keys stay technically possible, but unlimited buy keys plus a faulty strategy expose the proxy's whole loan-token balance. The missing role gate departs from rulebook A-1 and A-2, because the call is a callback entry point reached from a third party's transaction; the enabled flag admits the caller and the strategy key bounds it per market and direction, as a role would, and no exception has been requested yet |
| **Morpho Midnight** (maker) | Quoter signing key is compromised and used to sign offers the operator never intended | A signature authorizes nothing on its own: a signed offer only reaches settlement through an enabled, keyed callback, and that callback's `fundFill` re-validates it against live governance policy (tick bounds, both yield rails, make-enabled, the live continuous fee, the live loss factor, and zero debt after an exit) while the ratifier independently re-checks its freeze flag, the parties, the receiver, `reduceOnly` and the offer window, so a stolen key can only trade inside policy, never outside it; `maxOfferWindow` caps how long any signature stays live; the ratifier's freezer can remove the quoter, which invalidates every outstanding signature at once because the role is checked at ratification rather than at signing, or freeze the ratifier outright |
| **Morpho Midnight** (maker) | Rogue allocator halts maker mode: `cancelOfferGroup` retires a group the quoter uses | Liveness-only and moves no value: it can refuse a fill, never redirect or reprice one. It does not recall a published offer, so it is the taker's fill that reverts |
| **Morpho Midnight** (maker) | Rogue Midnight freezer halts maker mode: `disableMake(marketId)` on every market, repeated after each admin re-enable, `disableStrategy` on every strategy, and `cancelOfferGroup` on every group the quoter uses | Liveness only and moves no value: the role reaches exactly three levers, `disableMake(marketId)`, `disableStrategy(strategy)` and `cancelOfferGroup`. It can only zero `maxMakeOfferSize`, never enable or raise it, it can only disable a strategy, never enable one, and a cancelled group stays retired; it cannot un-cancel one. Midnight accepts a cancel for any group id, so a compromised canceller (allocator or `MIDNIGHT_FREEZER_ROLE`) can retire any group the quoter uses, including new ones; revoke the compromised role before quoting in new groups. Taker legs, redeem and allocator exits do not read `maxMakeOfferSize` or the enabled flag, and a cancel consumes only the proxy's own group. The `AccessControls` admin revokes the role, whose admin stays `DEFAULT_ADMIN_ROLE` |
| **Morpho Midnight** (maker) | More than one ratifier authorized for the proxy, so a freeze or deauthorization of one leaves another ratifying | Operating rule: exactly one authorized ratifier per proxy. A swap deploys a new ratifier, grants it its quoter, freezer and manager roles, then authorizes it and deauthorizes the old one in the same governance action; offers signed for the old ratifier die with its deauthorization, since the ratifier address is part of the offer. The fork suite asserts `isAuthorized[proxy][x]` holds for exactly one address, and monitoring alerts on `SetIsAuthorized` with `onBehalf` equal to the proxy |
| **Morpho Midnight** (maker) | Proxy frozen during an incident while offers rest. The deployment uses the standard `ALMProxy` (`PAU_PROXY`, `PAU_CONTROLLER` holding `CONTROLLER`), not `ALMProxyFreezable`, so a proxy freeze is the proxy admin revoking the controller's `CONTROLLER` role, a governance action | A proxy freeze stops maker fills in both directions, since the entry transfer and the exit pull are proxy calls, and it disables `cancelOfferGroup` and `setRatifierAuthorization`, which reach the venue through the proxy. The runbook therefore freezes every ratifier authorized for the proxy (one, under the operating rule) first, then has the Midnight freezer call `disableMake` or the admin deauthorize the ratifier, and an allocator or the Midnight freezer cancel the groups, all before any proxy freeze; the ratifier freeze and strategy-key zeroing need neither the proxy nor the facet, and `disableMake(marketId)` and `disableStrategy(strategy)` make no proxy call, so all four still work after a proxy freeze |
| **Morpho Midnight** (maker) | A phase 3 strategy holding `ALLOCATOR_ROLE` sources liquidity inside `onBuy`, in a transaction whose timing and size the taker chooses | The strategy is immutable, runs one hardcoded sourcing sequence and is audited on its own; the role reaches every rate limit `ALLOCATOR_ROLE` can spend, and only revoking it ends that; per fill the loan token `fundFill` sends it is at most the lesser of `maxMakeOfferSize`, its strategy key and the market key, while a venue key binds only what its sourcing draws through that venue. Sourcing with price impact can be sandwiched within the taker's transaction, and a slippage bound derived from a spot price the taker can move protects nothing. Venue keys are shared with human allocators, so a taker can consume their capacity. Offboarding disables the strategy, zeroes the keys and needs the allocator role admin to revoke the role |
| **Morpho Midnight** (maker) | An enabled, keyed strategy is compromised and calls `fundFill` with no fill behind it | The ratifier freeze does not reach the call. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can disable making on a market with `disableMake(marketId)`, which sets `maxMakeOfferSize` to zero and changes nothing else; it reads nothing from Midnight and stops every strategy on that market, fabricated `fundFill` calls included. Only the admin can enable making again, through the market config setter. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can also disable a strategy on every market with `disableStrategy(strategy)`, which can only turn it off; only the admin can enable it again, with `setStrategy`. `disableStrategy` is the fast stop for any strategy, roleless ones included: it stops the strategy on every market at once and needs only the strategy's address. For an operator-role strategy the `ALLOCATOR_ROLE` admin revokes the role through `AccessControls`, ending its allocator surface but not its roleless `fundFill` calls. Offboarding is the admin zeroing the strategy's keys; until the freezer acts, fabricated buys are bounded by the remaining strategy and market buy keys plus their slopes, at most `maxMakeOfferSize` per call, and the market buy key is kept finite so the bound never reaches the proxy's whole balance |

---

## Attack Scenarios and Responses

### Scenario 1: Allocator Key Compromise

**Attack:** Attacker gains access to allocator private key

**Response:**

1. The allocator role admin revokes `ALLOCATOR_ROLE` from the compromised account
2. System switches to backup allocator
3. Maximum loss bounded by rate limits at time of compromise

### Scenario 2: Repeated High-Slippage Transactions

**Attack:** Compromised allocator repeatedly executes trades at maximum allowed slippage

**Response:**

1. Rate limits bound total value extracted
2. Allocator role admin revokes `ALLOCATOR_ROLE` when attack detected
3. Slippage parameters limit per-transaction loss

### Scenario 3: DOS Attack

**Attack:** Compromised allocator spams transactions to prevent legitimate operations

**Response:**

1. Accept temporary operational disruption
2. Allocator role admin revokes `ALLOCATOR_ROLE` from the compromised account
3. Resume operations with backup allocator
4. Recovery procedures documented in `Attacks.t.sol`

### Scenario 4: Malicious Contract Interaction Attempt

**Attack:** Compromised allocator tries to interact with malicious contract

**Response:**

1. Rate limit key not configured for malicious contract
2. Transaction reverts automatically
3. No funds at risk

### Scenario 5: Compromised Midnight Funding Strategy

**Attack:** An enabled, keyed funding strategy calls `fundFill` directly with no fill behind it, drawing loan token from the proxy on the entry branch

**Response:**

1. The ratifier freeze does not stop it; the bound is the remaining strategy and market buy keys plus their slopes, at most `maxMakeOfferSize` per call
2. For an operator-role strategy, the `ALLOCATOR_ROLE` admin revokes its role through `AccessControls`, ending its allocator surface
3. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can disable making on a market with `disableMake(marketId)`, which sets `maxMakeOfferSize` to zero and changes nothing else; it reads nothing from Midnight and stops every strategy on that market, fabricated `fundFill` calls included. Only the admin can enable making again, through the market config setter. The Midnight freezer (`MIDNIGHT_FREEZER_ROLE` in `AccessControls`) can also disable a strategy on every market with `disableStrategy(strategy)`, which can only turn it off; only the admin can enable it again, with `setStrategy`. The freezer calls `disableStrategy`, which stops the calls on every market at once, roleless strategies included
4. The rate limits admin zeroes the strategy's keys, then the admin restores `maxMakeOfferSize` with `setMarketConfig` on any market where `disableMake` ran

---

## Assets NOT Considered Threats

| Item                       | Rationale                                       |
| -------------------------- | ----------------------------------------------- |
| **Gas costs**              | Operational expense, not security vulnerability |
| **Temporary DOS**          | Acceptable; recovery procedures exist           |
| **Slippage within limits** | Bounded by configuration; operational cost      |

---

## Security Invariants

The following invariants must always hold:

1. **Funds stay in system** - ALMProxy balance can only decrease through governance-approved operations
2. **Rate limits enforced** - No operation can exceed its configured rate limit
3. **Whitelist enforced** - Only configured addresses can be interacted with
4. **Allocator role admin can halt** - The admin of `ALLOCATOR_ROLE` can always revoke `ALLOCATOR_ROLE` from any allocator
5. **Governance supreme** - `DEFAULT_ADMIN_ROLE` can always recover funds and reconfigure system

---

## Audit Focus Areas

**Focus on:**

1. Rate limit bypass - Can any path avoid rate limit checks?
2. Whitelist bypass - Can unconfigured addresses be used?
3. Fund extraction - Can funds leave the PAU system unexpectedly?
4. Slippage manipulation - Can `maxSlippage` checks be bypassed?
5. Access control - Are role checks correctly implemented?

**Do NOT focus on:**

- Gas optimization (unless it affects security)
- DOS prevention (accepted risk, but still preferable to be mitigated if possible)
- Theoretical attacks requiring governance compromise
