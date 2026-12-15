// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import { Offer } from "../../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";

import {
    HashLib,
    PRICE_RATIFIER_V1_OFFER_TYPEHASH
} from "../../../lib/vault-v2/lib/midnight/src/ratifiers/libraries/HashLib.sol";

/**
 * @title  MidnightOfferHashLib
 * @notice `HashLib.hashPriceRatifierV1Offer` from Morpho Midnight, re-expressed so it compiles
 *         without via-IR. Upstream encodes seventeen values in one `abi.encode`, which is stack too
 *         deep for the legacy pipeline this repository builds with. Every encoded value is static,
 *         so `abi.encode(a..q)` is byte-identical to `bytes.concat(abi.encode(a..h), abi.encode(i..q))`.
 *         The typehash and the market hash are imported from upstream, not copied. Parity is proven
 *         end to end by the mainnet-fork suite, where the deployed-from-source
 *         `MidnightAdapterPriceRatifierV1` (built with via-IR) accepts roots computed here.
 */
library MidnightOfferHashLib {

    function hashPriceRatifierV1Offer(Offer calldata offer, address allowedTaker)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(bytes.concat(
            abi.encode(
                PRICE_RATIFIER_V1_OFFER_TYPEHASH,
                HashLib.hashMarket(offer.market),
                offer.buy,
                offer.maker,
                offer.start,
                offer.expiry,
                offer.tick,
                allowedTaker
            ),
            abi.encode(
                offer.group,
                offer.callback,
                keccak256(offer.callbackData),
                offer.receiverIfMakerIsSeller,
                offer.ratifier,
                offer.reduceOnly,
                offer.maxUnits,
                offer.maxAssets,
                offer.continuousFeeCap
            )
        ));
    }

}
