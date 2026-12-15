#!/usr/bin/env bash
# Builds the Morpho Vault V2 and Midnight adapter artifacts the MidnightVault fork tests deploy from
# bytecode. They pin solc 0.8.28 / 0.8.37 and build with via-IR, so they are compiled with the
# submodule's own foundry.toml instead of this repository's (solc 0.8.34, legacy pipeline).
set -euo pipefail

cd "$(dirname "$0")/../lib/vault-v2"

forge build \
    src/VaultV2Factory.sol \
    src/adapters/midnight/MidnightAdapterFactory.sol \
    src/adapters/midnight/ratifiers/MidnightAdapterPriceRatifierV1.sol
