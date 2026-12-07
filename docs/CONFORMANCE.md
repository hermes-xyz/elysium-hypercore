# Conformance suite

A Foundry test suite that an implementer of the HyperCore read precompiles (docs/SPEC.md) runs against a live node,
plus golden test vectors recorded from HyperEVM mainnet, the reference implementation.

## How it works

Foundry's EVM does not implement HyperCore precompiles. On a fork, a `staticcall` to `0x...0806` executes **locally**
and succeeds with **empty** output, exactly like a chain that lacks the precompile. The suite therefore sends every
read to the node under test as an `eth_call` (`vm.rpc`), so the node's own implementation answers. Reads that must
happen inside **one transaction** (consistency, gas, failure containment) use a probe: `ConsistencyProbe` is
executed as a contract **creation** inside `eth_call` (no `to` field); its constructor performs the calls and
returns the raw results in place of runtime code. Nothing is deployed and no transaction is sent.

```
forge test ──> RemoteConformanceTest (C01..C14, D01)
                 │  single reads ─────────────── eth_call {to: 0x...080x, data}           ──> node under test
                 │  one-transaction reads ────── eth_call {data: probe initcode + args}   ──> node under test
                 └─ C13 freshness ────────────── eth_call to a reference HyperEVM node
               MockConformanceTest  (same requirements, in-process, against MockHyperCore: checks the suite itself)
               GoldenVectorsTest    (offline: decoders and decimals against recorded HyperEVM outputs)
```

The requirement logic lives once, in `test/conformance/HyperCoreConformance.sol`, behind six backend hooks; the
remote and mock backends implement them.

## Running it

```bash
# against any node: either fork it...
forge test --fork-url <rpc> --match-path 'test/conformance/*' -vv
# ...or point the suite at it without forking
CONFORMANCE_RPC=<rpc> forge test --match-path 'test/conformance/*' -vv

# freshness (C13) needs a reference node that has the precompiles (HyperEVM)
CONFORMANCE_REFERENCE_RPC=https://rpc.hyperliquid.xyz/evm forge test --fork-url <rpc> --match-path 'test/conformance/*' -vv

# level 2: determinism of past-block reads (D01), required for an Orbit chain
CONFORMANCE_LEVEL=2 forge test --fork-url <rpc> --match-path 'test/conformance/*' -vv
```

Without an RPC, the remote tests are skipped (`no RPC: pass --fork-url or set CONFORMANCE_RPC`). Against a chain
without the precompiles they are skipped with `HyperCore precompiles not present on this chain`. The mock suite and the
golden vectors always run (CI runs them).

Configuration (environment variables, all optional):

| Variable | Default | Meaning |
|---|---|---|
| `CONFORMANCE_RPC` | (fork URL) | node under test, if not forking |
| `CONFORMANCE_PERPS` | `0,1,159` | perp indexes to test (BTC, ETH, HYPE on mainnet) |
| `CONFORMANCE_SPOTS` | `107` | spot indexes to test (HYPE/USDC on mainnet) |
| `CONFORMANCE_UNKNOWN_INDEX` | `4000000000` | an index that must not exist |
| `CONFORMANCE_CROSS_PERP` / `_SPOT` | `159` / `107` | one asset listed as perp and spot, for the decimals cross-check |
| `CONFORMANCE_MAINNET_METADATA` | `true` | also check mainnet metadata (perp 0 is BTC with szDecimals 5, ...) |
| `CONFORMANCE_WAIT_MS` | `3000` | wait between the two samples of C12 (and D01) |
| `CONFORMANCE_MAX_LAG_BLOCKS` | `1300` | C13 bound, in HyperCore blocks |
| `CONFORMANCE_REFERENCE_RPC` | unset | reference node for C13 (C13 is skipped without it) |
| `CONFORMANCE_LEVEL` | `1` | `2` adds D01 |

For a testnet, set `CONFORMANCE_MAINNET_METADATA=false` and choose indexes that exist there.

## Requirements and tests

| Test | Requirement (docs/SPEC.md) | What is checked |
|---|---|---|
| C01 `l1BlockNumber_encoding` | S4, section 3 | empty input; exactly one 32-byte word; fits uint64; non-zero |
| C02 `markPx_encoding` | section 4 | one word, uint64, non-zero, for each configured perp |
| C03 `oraclePx_encoding` | section 4 | same for oraclePx |
| C04 `spotPx_encoding` | section 4 | same for spotPx |
| C05 `perpAssetInfo_decodes` | section 4 | decodes as `L1Read.PerpAssetInfo`; `szDecimals <= 6`; mainnet: BTC/5, ETH/4 |
| C06 `spotAndTokenInfo_decode` | section 4 | `SpotInfo`, `TokenInfo` decode; base `szDecimals <= 8`; mainnet: spot 107 = [150, 0], token 150 = HYPE/2 |
| C07 `decimals_consistent` | section 4 | mark, oracle and BBO in the same raw units (within 5%); the same asset priced as perp (`raw / 10^(6 - szDecimals)`) and as spot (`raw / 10^(8 - szDecimals)`) agrees within 5% |
| C08 `unknownIndex_fails` | E1 | unknown index fails at markPx, oraclePx, spotPx, perpAssetInfo |
| C09 `malformedInput_fails` | E1 | empty and 31-byte inputs to markPx fail; input to l1BlockNumber does not change the output shape |
| C10 `failureIsContainedInCallFrame` | E2 | inside one transaction a failed read returns failure to the caller, the next read succeeds, and the failure costs at most the gas forwarded |
| C11 `consistentWithinOneTransaction` | S2 | l1BlockNumber, markPx, oraclePx read twice in one transaction are identical |
| C12 `l1BlockMonotonicAndAdvancing` | S3, F1 | two samples `CONFORMANCE_WAIT_MS` apart: the second l1BlockNumber is greater |
| C13 `freshnessAgainstReference` | F1 | lag behind a reference HyperEVM node <= `CONFORMANCE_MAX_LAG_BLOCKS` |
| C14 `scalarGasWithinLibraryCap` | G2 | each scalar read costs < 30,000 gas including CALL overhead (logged) |
| D01 `historicalReadsAreReproducible` | D2 (level 2) | the same past-block eth_call returns the same value when repeated later |

## Results on HyperEVM mainnet (reference implementation)

Run on 2026-12-07 against `https://rpc.hyperliquid.xyz/evm` (chain id 999), HyperEVM blocks around 53,295,600,
HyperCore blocks around 1,249,326,500:

```
CONFORMANCE_REFERENCE_RPC=https://rpc.hyperliquid.xyz/evm \
  forge test --fork-url https://rpc.hyperliquid.xyz/evm --match-path 'test/conformance/*' -vv

RemoteConformanceTest: 14 passed, 0 failed, 1 skipped (D01: level 2 only)
  C01 l1BlockNumber 1249326537
  C02 markPx  0 476310 | 1 145340 | 159 581895
  C03 oraclePx 0 476475 | 1 145395 | 159 581898
  C04 spotPx 107 58196000
  C05 perp 0 BTC 5 | perp 1 ETH 4 | perp 159 HYPE 2
  C06 spot 107 @107 HYPE
  C07 perp price (wad) 58191000000000000000   spot price (wad) 58196000000000000000
  C10 gas consumed by a failed read (cap 50000) 50584      -> a failure consumes everything forwarded
  C12 l1BlockNumber 1249326519 -> 1249326596 over ~3 s; chain block 53295596 -> 53295601
  C13 reference / tested / lag (HyperCore blocks) 1249326539 1249326534 5   (two requests to the same RPC)
  C14 gas 0x809 2706 | 0x806 3766 | 0x807 3765 | 0x808 3766
GoldenVectorsTest: 6 passed
MockConformanceTest: 14 passed, 1 skipped
```

Level 2 on HyperEVM:

```
CONFORMANCE_LEVEL=2 forge test --fork-url https://rpc.hyperliquid.xyz/evm --match-test D01 -vv
[FAIL: l1BlockNumber at a past block changed between two queries: ...4a76f6af != ...4a76f6e4]
```

This is expected and is the point of D01: HyperEVM's public RPC answers a past-block `eth_call` to a precompile with
the **current** HyperCore state (for example, `l1BlockNumber` at an older HyperEVM block returned a higher HyperCore
block than at a newer one). An Orbit chain must not behave this way (SPEC section 7).

Against Elysium today:

```
forge test --fork-url https://rpc.elysium.kinetiq.xyz --match-path 'test/conformance/*' --match-contract Remote
RemoteConformanceTest: 0 passed, 0 failed, 15 skipped
  [SKIP: HyperCore precompiles not present on this chain (eth_call to 0x...0809 gave no word)]
```

## Golden vectors

`test/conformance/vectors/hyperevm-mainnet.json` holds the exact input and output bytes of 16 calls, all executed in
**one** `eth_call` (so they reflect the same HyperCore block), recorded at HyperEVM block 53,294,510 (timestamp
1,796,677,952), HyperCore block 1,249,311,458:

| Call | Output (decoded) | Price | Gas incl. CALL |
|---|---|---|---|
| `l1BlockNumber()` | 1,249,311,458 | | 2,708 |
| `markPx(0)` / `oraclePx(0)` | 475,530 / 475,670 | BTC 47,553.0 / 47,567.0 (szDecimals 5, 1 decimal) | 3,766 / 3,767 |
| `markPx(1)` / `oraclePx(1)` | 144,930 / 144,990 | ETH 1,449.30 / 1,449.90 (szDecimals 4, 2 decimals) | 3,766 / 3,767 |
| `markPx(159)` / `oraclePx(159)` | 577,230 / 577,153 | HYPE 57.7230 / 57.7153 (szDecimals 2, 4 decimals) | 3,766 / 3,767 |
| `spotPx(107)` | 57,702,000 | HYPE/USDC 57.702000 (base szDecimals 2, 6 decimals) | 3,766 |
| `bbo(0)` | bid 475,490, ask 475,500 | | 4,830 |
| `perpAssetInfo(0)` / `(1)` / `(159)` | ("BTC", 56, 5, 40, false) / ("ETH", 55, 4, 25, false) / ("HYPE", 52, 2, 10, false) | | 11,206 |
| `spotInfo(107)` | ("@107", [150, 0]) | | 9,081 |
| `tokenInfo(150)` | ("HYPE", [107, 207, 232, 255], 0, 0x0, 0x0, 2, 8, 0) | | 19,712 |
| `markPx(4000000000)` | fails | | 250,586 (all of the 250,000 forwarded) |
| `markPx(<empty input>)` | fails | | 250,575 |

How to use them:

- **Inputs** are exact: feed them to your implementation.
- **Metadata outputs** (`perpAssetInfo`, `spotInfo`, `tokenInfo`) should match **byte for byte** as long as
  Hyperliquid does not change those parameters; `GoldenVectorsTest` also checks that each is the canonical ABI
  encoding of its decoded value.
- **Price outputs** show the shape (one word, uint64) and the scaling; the values move.

Re-recording (writes the file; the `record` profile grants write access to the vectors directory):

```bash
FOUNDRY_PROFILE=record RECORD_VECTORS=1 forge test --fork-url https://rpc.hyperliquid.xyz/evm \
  --match-contract RecordVectors -vv
```

## Notes for implementers

- The suite treats "call failed" and "eth_call returned an error" the same way. HyperEVM answers a failing
  precompile with JSON-RPC error `-32003` (`EVM error: PrecompileError`).
- The probe is sent with a 10,000,000 gas cap; a node whose `eth_call` cap is lower must raise it for C10, C11, C14.
- C12 and D01 sleep in real time (`vm.sleep`). On a load-balanced RPC, consecutive requests can hit nodes at
  different heights; C12 reports chain heights to make that visible.
- C13 compares two independent requests made back to back; a lag of a few HyperCore blocks is measurement noise
  (HyperCore produced about 13 blocks per second in our sample).
