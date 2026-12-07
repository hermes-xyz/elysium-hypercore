#!/usr/bin/env bash
# Installs the pinned Solidity dependencies into lib/ without creating git submodules or commits.
set -euo pipefail
cd "$(dirname "$0")/.."
FORGE_STD_TAG="v1.17.0"
if [ ! -f lib/forge-std/src/Test.sol ]; then
  forge install "foundry-rs/forge-std@${FORGE_STD_TAG}" --no-git
fi
