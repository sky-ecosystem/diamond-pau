---
facet: MidnightVaultFacet
dir: midnight-vault
chains: [mainnet]
integration_doc: (spike, none yet)
dependencies: [lib/vault-v2 @ 209a2f97, source only for types/libraries (with lib/midnight @ ed04d92a); Morpho's deployed mainnet contracts at runtime]
status: SPIKE (design proposal plus a mainnet-fork proof, not production code)
---

# Midnight via Vault V2 Spec (spike)

An alternative to the `MidnightFacet` in sky-ecosystem/diamond-pau#258 (taker mode) and #259
(maker mode). Instead of the ALMProxy holding Midnight credit directly, the proxy holds shares of a
governance-curated **Morpho Vault V2** whose only adapter is Morpho's **`MidnightAdapter`**. The
proxy enters and exits the vault with the existing `ERC4626Facet`. The proxy is the vault's **only
external allocator**, and `MidnightVaultFacet` is the only way the Planner can use that role, so
every Midnight trade, maker offer and withdrawal stays behind the PAU rules engine:
`ALLOCATOR_ROLE`, per-market rate limits and per-market price, fee and loss bounds.

## 1. Why this shape

| Concern | #258/#259 `MidnightFacet` | This design |
|---|---|---|
| Who holds the credit | ALMProxy, directly on Midnight | `MidnightAdapter`, owned by a Vault V2 the proxy holds shares of |
| Custody and callback code | Facet plus take buffer, vendored Midnight id and tick maths with parity tests, roleless `fundFill`, funding strategies, external ratifier (strategies and ratifier not yet built) | Morpho's adapter (immutable, audit drafts dated 2026-10-12) does custody, callbacks, consent and valuation. The facet only pre-checks, meters and post-checks |
| Maker mode | Quoter-signed offers through a bespoke ratifier, `fundFill` without a role (departs from rulebook A-1/A-2), `MIDNIGHT_FREEZER_ROLE` | The adapter is its own ratifier and callback. Offers are ratified one at a time through the facet under `ALLOCATOR_ROLE` and metered at ratification. No roleless entry point and no facet-local role |
| Planner revocation | `ALLOCATOR_ROLE` (Administered Agent) | Same. Vault-side revocation is never needed because the Planner holds no vault role |
| Emergency stop on resting offers | `MIDNIGHT_FREEZER_ROLE` in the facet | Vault **sentinel** (not the Planner): unratify roots, retire groups, disable sub-ratifiers, cut caps |
| Valuation | Units held at face; PAU accounting reads Midnight | Vault share price: amortised net credit (Morpho's valuation), losses marked immediately |

## 2. Architecture

```
            Planner (Administered Agent holds ALLOCATOR_ROLE)
                 │
                 ▼
   PAU Controller ──► ERC4626Facet ──── deposit / withdraw ────► Vault V2 (owner+curator: governance)
          │                                                         ▲   │ sentinel: freezer key
          └──► MidnightVaultFacet ── ALMProxy.doCall ──┐            │   │
                                                       │ allocator  │   ▼
                                                       ├──────────► Vault V2.deallocate / setMaxRate
                                                       ├──────────► MidnightAdapter.take / setConsumed / setIsSubRatifier
                                                       └──────────► MidnightAdapterPriceRatifierV1.setIsRootRatified
                                                                         │
   third-party taker ──► Midnight.take(adapter offer) ──► adapter.isRatified ──► sub-ratifier (view)
                                                     └──► adapter.onBuy / onSell ──► vault allocate / deallocate
```

### 2.1 Closure: why the facet is the complete list of Planner powers

Every allocator-gated function in the Vault V2 / adapter / ratifier stack checks
`vault.isAllocator(msg.sender)`, or, for the ratifiers, `isAllocator(onBehalf)` with
`msg.sender == onBehalf || midnight.isAuthorized(onBehalf, msg.sender)`. Governance makes the
ALMProxy and the adapter the only allocators. The adapter only acts inside Midnight callbacks. The
proxy only acts through facet `doCall`s. Therefore:

| Allocator power | Where | Facet treatment |
|---|---|---|
| `adapter.take` | adapter | **Exposed**, `take` (ALLOCATOR_ROLE): price bounded, rate limited, funding forced to vault idle |
| `vault.deallocate(adapter, abi.encode(market), assets)` | vault | **Exposed**, `withdrawToVault` (ALLOCATOR_ROLE): rate limited |
| `ratifier.setIsRootRatified(adapter, root, true, proxy)` | sub-ratifier | **Exposed**, `ratifyOffer` (ALLOCATOR_ROLE): the facet computes the root from a fully checked offer and debits its size |
| `ratifier.setIsRootRatified(..., false, proxy)`, `adapter.setConsumed` | ratifier, adapter | **Exposed** only as `cancelOffer` (ALLOCATOR_ROLE) on offers the facet ratified |
| `adapter.setIsSubRatifier` | adapter | **Admin**, `setSubRatifier` (DEFAULT_ADMIN_ROLE) |
| `vault.setMaxRate` | vault | **Admin**, `setMaxRate` (DEFAULT_ADMIN_ROLE) |
| `vault.allocate` | vault | **Not exposed** (the adapter's `allocate` only accepts self-reports anyway) |
| `vault.setLiquidityAdapterAndData` | vault | **Not exposed** |
| `ratifier.setIsRootRatifiedWithSig` | ratifier | **Unreachable**: needs an `ecrecover` signature from an allocator, and the proxy is a contract |
| `midnight.setIsAuthorized(x, true, proxy)` | Midnight | **Not exposed**. If it were, `x` could ratify on the proxy's behalf |
| `vault.forceDeallocate` (shareholder) | vault | **Not exposed** |

Fork tests `MidnightVault_ClosureTests` check each unreachable row.

## 3. Functions

All functions are `nonReentrant`. Errors are `MidnightVaultFacet/...` strings. Every value-moving
leg is measured on the vault's idle loan-token balance, so the facet never trusts a reported figure
on its own.

### Shared validation

- `_validateAdapter(adapter)`: `adapterFactory.isCreated(adapter)` (so the code is the audited
  adapter), `adapter.midnight() == midnight`, and `vaultFactory.isVaultV2(adapter.parentVault())`.
  The three addresses are facet immutables, so a beacon upgrade changes them.
- `_validateMarket(market, asset)`: `market.midnight == midnight` and `market.loanToken == asset`.
  The id is `IdLib.toId(market)`, imported from Midnight rather than vendored.
- Onboarded means `config.minSellTick != 0`.

### `setMarketConfig(address adapter, Market market, MarketConfig config)`
- **Role:** DEFAULT_ADMIN_ROLE
- **Checks:** adapter and market validation; the market exists on Midnight
  (`tickSpacing(id) != 0`); `maxBuyTick <= MAX_TICK`; `minSellTick <= MAX_TICK` and prices above
  zero; `maxSellYield != 0`.
- **Config fields** (`(adapter, marketId)`):
  - `maxBuyTick`: tick ceiling on a buy. `0` disables buying.
  - `minSellTick`: tick floor on a sell. Also the onboarded flag.
  - `minBuyYield` / `maxSellYield`: bps per year, simple, ACT/365.
  - `maxContinuousFee`: per second, WAD, Midnight's own unit.
  - `maxOfferDuration`: seconds. `0` disables making.
  - `maxLossFactor`

### `setSubRatifier(address adapter, address subRatifier, bool enabled)`
- **Role:** DEFAULT_ADMIN_ROLE.
- **Effect:** stores the facet allowlist and `doCall`s `adapter.setIsSubRatifier`. Only
  `MidnightAdapterPriceRatifierV1` is supported by `ratifyOffer` in this spike.

### `setMaxRate(address adapter, uint256 maxRate)`
- **Role:** DEFAULT_ADMIN_ROLE.
- **Effect:** `doCall`s `vault.setMaxRate`. Vault V2 ships with `maxRate == 0`, under which the
  share price never rises, and reserves the setter to allocators.

### `take(address adapter, Offer offer, bytes ratifierData, uint256 units, uint256 assetsBound) returns (uint256 assets)`
- **Role:** ALLOCATOR_ROLE.
- **Direction:** taking a sell offer buys credit (vault idle out). Taking a buy offer sells credit
  (vault idle in).
- **Pre-checks:**
  - `units != 0`, `offer.maker != adapter`, market onboarded.
  - `ttm = maturity - now` (floored at 0); `fee = midnight.settlementFee(id, ttm)`;
    `price = tickToPrice(offer.tick)`.
  - **Buy:** `maxBuyTick != 0`; `continuousFee(id) <= maxContinuousFee`;
    `lossFactor(id) <= maxLossFactor`; `price + fee <= buyPriceCeiling(ttm)`.
  - **Sell:** `assetsBound != 0`; `price >= sellPriceFloor(ttm) + fee`.
- **Call:** `doCall(adapter, take(offer, ratifierData, units, cb))`. `cb` is
  `abi.encode(address(0), "", address(0))` (vault idle funding, no bound contract) on a buy and
  empty on a sell, as the adapter's `onSell` requires.
- **Post-checks:**
  - `debt(id, adapter) == 0`.
  - The change in vault idle equals `buyerAssets` (buy) or `sellerAssets` (sell).
  - `buyerAssets <= assetsBound` (buy) or `sellerAssets >= assetsBound` (sell).
- **Rate limit:** decreases `LIMIT_MIDNIGHT_VAULT_BUY` or `_SELL`, keyed
  `makeAddressBytes32Key(key, adapter, marketId)`, by the measured assets. No refill on the
  opposite key.
- **Opaque bytes:** `ratifierData` goes to the counterparty's ratifier unchanged.

### `withdrawToVault(address adapter, Market market, uint256 assets)`
- **Role:** ALLOCATOR_ROLE.
- **Effect:** `doCall(vault, deallocate(adapter, abi.encode(market), assets))`, which withdraws
  repaid units at par into vault idle. The vault idle change must equal `assets`.
- **Rate limit:** decreases `LIMIT_MIDNIGHT_VAULT_WITHDRAW` by `assets`.
- **Then:** the proxy exits with `erc4626_withdraw`, under the existing ERC4626 keys.

### `ratifyOffer(address adapter, address subRatifier, Offer offer, address allowedTaker) returns (bytes32 root)`
- **Role:** ALLOCATOR_ROLE.
- **Checks:**
  - `subRatifier` is enabled in the facet; market onboarded; `maxOfferDuration != 0`.
  - Shape:
    - `maker == ratifier == callback == adapter`; `reduceOnly == !buy`.
    - Buy: `receiverIfMakerIsSeller == 0` and `callbackData == abi.encode(0, "", 0)` (vault idle
      funding only, so no funding from other adapters or markets).
    - Sell: `receiverIfMakerIsSeller == adapter` and empty `callbackData`.
  - Size: exactly one of `maxUnits` / `maxAssets` is non-zero, and it is `< type(uint128).max`, so
    a cancel can always exceed it.
  - Window: `expiry > max(start, now)` and `expiry - max(start, now) <= maxOfferDuration`.
  - Group: never used through the facet for this adapter, and `consumed(adapter, group) == 0`.
  - Price (the maker pays no settlement fee, because Midnight charges the taker). A fixed price
    yields more the shorter the term, so each side is checked at its worst point in the window:
    - **Buy:** `continuousFee`, `lossFactor` and `maxBuyTick` as on `take`;
      `continuousFeeCap <= maxContinuousFee`, which Midnight enforces at every fill; and
      `price <= buyPriceCeiling(ttm at max(start, now))`.
    - **Sell:** `price >= sellPriceFloor(ttm at expiry)`.
- **Rate limit:** decreases the buy or sell key by the **whole size** at ratification.
- **Call:** `root = hashPriceRatifierV1Offer(offer, allowedTaker)`, a one-leaf tree whose root is
  the leaf and whose proof is empty. Then `doCall(subRatifier, setIsRootRatified(adapter, root,
  true, proxy))`, and the facet records `(marketId, subRatifier, root, size, buy, active)` against
  `(adapter, group)`.
- **Takers pass:** `ratifierData = abi.encode(subRatifier, abi.encode(root, 0, new bytes32[](0), allowedTaker))`.

### `cancelOffer(address adapter, bytes32 group) returns (uint256 refund)`
- **Role:** ALLOCATOR_ROLE. The offer must be active.
- **Effect:** reads `consumed`, then `doCall`s `adapter.setConsumed(group, type(uint128).max)`
  (irreversible) and `setIsRootRatified(..., false, proxy)`.
- **Refund:** `size - min(consumed, size)` goes back to the same key via
  `_tryIncreaseRateLimit`, so a key governance has zeroed is not revived.

### Views
`midnight`, `adapterFactory`, `vaultFactory`, `getMarketConfig`, `isSubRatifierEnabled`,
`getOffer`, `get{Buy,Sell,Withdraw}RateLimitKey`, `buyPriceCeiling(adapter, id, ttm)`,
`sellPriceFloor(adapter, id, ttm)`.

## 4. Price bounds

With `r(bps) = bps * 1e18 / (10_000 * 365 days)`:

- `buyPriceCeiling(ttm) = min(tickToPrice(maxBuyTick), floor(1e36 / (1e18 + r(minBuyYield) * ttm)))`
- `sellPriceFloor(ttm) = max(tickToPrice(minSellTick), ceil(1e36 / (1e18 + r(maxSellYield) * ttm)))`

These are gross prices, like #258. The continuous fee is bounded separately (`maxContinuousFee`,
and the offer's `continuousFeeCap`). The adapter also enforces the curator's
`minNetBuyRate` / `maxNetSellRate` net of fees, plus the `shortfallAllowance`, as a second line.

## 5. Why metering maker offers at ratification is sound

A fill moves at most `units * price <= units` loan tokens, because prices never exceed par. Midnight
bounds each group's cumulative consumption by the offer's `maxUnits`, or by `maxAssets` if that is
set. The facet makes every ratified offer use a fresh group, so all fills of that offer together
move at most `size`, and `size` was debited up front. The debit is therefore an upper bound on
everything that can ever fill, whoever takes it and whenever, including after the Planner is
revoked.

A cancel credits back `size - consumed`. That is exact, because the group is retired in the same
call (`setConsumed(max)`) and Midnight never lets `consumed` fall. Nobody outside the facet can
ratify for the adapter: the vault sentinel can only unratify, and `WithSig` needs an allocator's
EOA signature. So no fill can happen against an un-metered root.

## 6. Rate limit keys

| Key | Tuple | Spent by |
|---|---|---|
| `LIMIT_MIDNIGHT_VAULT_BUY` | `(adapter, marketId)` | taker buy (measured `buyerAssets`); maker buy offer (`size`, at ratify; refunded on cancel) |
| `LIMIT_MIDNIGHT_VAULT_SELL` | `(adapter, marketId)` | taker sell (measured `sellerAssets`); maker sell offer (`size`, at ratify; refunded on cancel) |
| `LIMIT_MIDNIGHT_VAULT_WITHDRAW` | `(adapter, marketId)` | `withdrawToVault` |
| `LIMIT_4626_DEPOSIT` / `_WITHDRAW` | existing `ERC4626Facet` keys on the vault | proxy in and out of the vault |

No leg refills a key of the other direction. Entry room comes back only from each key's slope, as
in #258.

## 7. Governance onboarding (one spell)

1. Reference Morpho's canonical mainnet deployments (docs.morpho.org/developers/contracts/addresses).
   They are byte-identical to `lib/vault-v2` @ 209a2f97, except for immutables:

   | Contract | Address | Deployed at block |
   | --- | --- | --- |
   | `VaultV2Factory` | `0xA1D94F746dEfa1928926b84fB2596c06926C0405` | before 25970000 |
   | `MidnightAdapterFactory` (`midnight()` = `0x4716…045f`) | `0xBE0D5e9092274210e12482F709B14782E0769699` | 26608736 |
   | `MidnightAdapterPriceRatifierV1` | `0x5d0c11c0A93a612D84c01542E6540077bC4837E6` | 26608741 |
   | `MidnightAdapterRateRatifierV1` | `0x16e40b8Ab2966647e57FeB841473B4A891242C07` | |
   | `IKRCompatibleEnterGateFactory` | `0x977a563a2653ed41A525b75bE074Cd2889323737` | 26608742 |
   | `RegistryList` (Morpho Registry) | `0x3696c5eAe4a7Ffd04Ea163564571E9CD8Ed9364e` | |

   Add them to the address registry.
2. Create the vault with owner = Spark proxy and curator = Spark proxy (or a curator module).
3. Create the adapter with `MidnightAdapterFactory.createMidnightAdapter`. The spike uses no
   durations and `enterGateFactory = 0`. **Morpho listing** (only needed if the vault points at
   the Morpho Registry, or wants to appear in Morpho's app) instead requires:
   - exactly the eight duration thresholds (3, 7, 14, 30, 60, 90, 180 and 365 days), each with caps;
   - `enterGateFactory` = `IKRCompatibleEnterGateFactory`;
   - `maxTtm <= 200 days` and `maxMarkets = 100`;
   - 3-day timelocks on `increaseMaxTtm`, `increaseMaxMarkets`, `setForceSellable` and `forceRemove`;
   - registry admission before `addAdapter`.

   See docs.morpho.org/curate/tutorials-v2/deploy-midnight-adapter.
4. Vault:
   - `setIsAllocator(ALMProxy)` and `setIsAllocator(adapter)`; `addAdapter(adapter)`.
   - Absolute and relative caps for the adapter id, each market family id and each collateral id.
   - `setIsSentinel(freezer)`.
   - Fees 0 (or to Spark).
   - Leave `liquidityAdapter` unset: the Midnight adapter cannot be one.
   - **Recommended for production:** a `receiveSharesGate` that admits only the ALMProxy, so no
     outsider can hold shares or force in-kind redemption; and timelocks on the adapter's
     `increaseMaxMarkets`, `increaseMaxTtm`, `setForceSellable` and `forceRemove`, set before the
     adapter is added.
5. Adapter guardrails (curator): `increaseMaxMarkets`, `increaseMaxTtm`, `increaseMaxNetSellRate`,
   `increaseMinNetBuyRate`, `increaseShortfallAllowance`.
6. PAU:
   - `midnightVault_setMarketConfig`, `midnightVault_setSubRatifier(priceRatifier)` and
     `midnightVault_setMaxRate`.
   - Rate limits on the three keys per market.
   - `erc4626_setMaxExchangeRate` and the ERC4626 deposit/withdraw keys for the vault.

## 8. Remaining risks and gaps

- **Valuation is smoothed.** Shares are priced on amortised net credit. A below-value sale lowers
  future rates within `shortfallAllowance` instead of marking a loss.
- **A loss after ratification.** A maker buy offer is checked for `lossFactor` when it is
  ratified, not at fill time. Exposure is bounded by `maxOfferDuration`, the size already debited,
  and the sentinel's kill switch. Closing this fully needs a small view-only "PAU guard"
  sub-ratifier that reads the live `lossFactor` (not built).
- **Resting offers outlive a Planner revocation**, within the metered size and the window. The
  vault sentinel kills them at once (tested).
- **Two configuration layers**, vault curator and facet, both set by governance.
- **Audits:** the adapter audits in the repository (Cantina, Sherlock, TrustSec) are drafts. Morpho
  has deployed the stack on mainnet (block 26608736), and the spike runs against those deployments.
- **Unbounded `maxUnits` offers** (`type(uint128).max`) are refused. Use `type(uint128).max - 1` at
  most, per Midnight's own guidance.

## 9. Spike status

Built and passing on a mainnet fork (block 26620000) against Morpho's deployed Midnight singleton
`0x4716…045f`, `VaultV2Factory`, `MidnightAdapterFactory` and `MidnightAdapterPriceRatifierV1` (no
Morpho contracts are compiled or deployed by the tests): 36 tests in `test/mainnet-fork/MidnightVault.t.sol`, covering:

- **Closure:** the Planner cannot reach any vault, adapter or ratifier allocator function directly;
  a Planner-key signature cannot ratify; the Planner cannot call admin functions; strangers cannot
  call the facet; untrusted adapters are rejected.
- **Taker:** buy, sell, and `withdrawToVault` followed by `erc4626_withdraw`, end to end. Each
  bound fails as expected: price, yield, `maxAssetsIn`, `minAssetsOut`, continuous fee, loss factor
  and rate limits. Debt cannot be opened.
- **Maker:**
  - Buy and sell offers ratified and filled by third parties, with the full size debited at
    ratification and the exact refund on cancel.
  - A fully filled offer refunds nothing, and a cancelled or expired offer cannot fill.
  - Each ratification check rejects as expected: funding source, window, price, `continuousFeeCap`,
    group reuse, shape, loss factor, sub-ratifier allowlist.
  - Revoking the Planner leaves a resting offer within its metered size, and the sentinel's
    unratify kills it.
- **Hash parity:** the facet's root equals the deployed `MidnightAdapterPriceRatifierV1`'s
  leaf hash, proven by the successful third-party fills.

To run:

```
git submodule update --init --recursive
MAINNET_RPC_URL=... forge test --match-path test/mainnet-fork/MidnightVault.t.sol
```

Not done (production follow-ups):

- `MidnightAdapterRateRatifierV1` support (rate in the leaf) and multi-leaf trees.
- The guard sub-ratifier.
- Unit and integration tests in the repository's usual layout, `Attacks.t.sol` coverage, and
  `FacetVersions` / `IMainnetControllerFull` / `ForkTestBase` wiring.
- `docs/` (integration, rate limits, threat model).
- An optional combined `withdrawToVault` plus ERC4626 exit.
- Optionally replace the recursive `lib/vault-v2` submodule (needed only for types, `IdLib`,
  `TickLib` and `HashLib`) with `morpho-org/midnight` plus minimal adapter interfaces.
- An exception note for the `MidnightOfferHashLib` re-expression: it imports the upstream typehash
  and market hash, and only splits one `abi.encode` to avoid stack-too-deep without via-IR.
