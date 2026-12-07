# Proposed native HyperCore read interface for Elysium

Status: draft proposal for discussion. Not affiliated with or endorsed by Kinetiq or Hyperliquid. The key words MUST,
SHOULD and MAY are used as in RFC 2119.

## Contents

1. [Goal](#1-goal)
2. [Compatibility principle: mirror HyperEVM 1:1](#2-compatibility-principle-mirror-hyperevm-11)
3. [Calling convention](#3-calling-convention)
4. [Precompile reference](#4-precompile-reference)
5. [Which HyperCore state a read reflects](#5-which-hypercore-state-a-read-reflects)
6. [Freshness, staleness and a delayed feed](#6-freshness-staleness-and-a-delayed-feed)
7. [Determinism and fraud proofs](#7-determinism-and-fraud-proofs)
8. [Gas schedule](#8-gas-schedule)
9. [Failure behaviour](#9-failure-behaviour)
10. [Proposed extension: feed metadata](#10-proposed-extension-feed-metadata)
11. [CoreWriter (writes): out of scope](#11-corewriter-writes-out-of-scope)
12. [Security considerations](#12-security-considerations)
13. [Open questions for Kinetiq](#13-open-questions-for-kinetiq)
14. [Conformance](#14-conformance)

## 1. Goal

Let contracts on Elysium read HyperCore state (prices, asset metadata, balances, positions, margin) synchronously,
the way contracts on HyperEVM already do, with semantics that are precise enough for an optimistic rollup: every
validator must compute the same result, and every contract must know how old the data is.

Non-goals: writing to HyperCore (section 11); reading HyperCore state that HyperEVM does not expose.

## 2. Compatibility principle: mirror HyperEVM 1:1

An Elysium implementation SHOULD expose the read precompiles **at the same addresses, with the same input encodings,
the same output encodings and the same index spaces as HyperEVM mainnet**. Rationale:

- **Portability.** Contracts, libraries (`L1Read.sol`, this repository's `HyperCorePrecompiles`), SDKs, audits and
  tests written for HyperEVM work on Elysium unchanged. A protocol that deploys on both chains has one code path.
- **No collisions.** On a Nitro chain the precompile space in use is `0x01`-`0x11` (Ethereum), `0x64` and the
  following ArbOS precompiles (ArbSys, ArbGasInfo, ArbRetryableTx at `0x6e`, ...), `0xc8`/`0xc9` (NodeInterface),
  `0xff` (ArbDebug) and `0x100` (P256VERIFY). The range `0x800`-`0x8ff` is free.
- **Detection.** Because the addresses are fixed and nobody can deploy code at them, a contract can detect native
  support at run time (a staticcall to `0x...0809` that returns exactly 32 bytes) and switch backends without an
  upgrade (`HyperCoreReader` does this).

An implementation MUST NOT place a precompile with *different* semantics at any address HyperEVM uses or may use in
the `0x800`-`0x8ff` range. Elysium-specific additions (section 10) SHOULD live outside that range.

Index spaces: Elysium mainnet SHOULD mirror HyperCore mainnet (perp 0 is BTC, spot 107 is HYPE/USDC, token 150 is
HYPE, ...). A test network SHOULD mirror HyperCore testnet, and say so.

## 3. Calling convention

Identical to HyperEVM:

- The input is the raw ABI encoding of the arguments, **without** a 4-byte selector. Example: `markPx(0)` is called
  with 32 zero bytes; `l1BlockNumber()` with empty input.
- The output is the raw ABI encoding of the return value (one word for scalars; the standard head/tail encoding for
  structs with dynamic members, starting with the 0x20 offset word).
- The precompiles are called with `STATICCALL` (or `CALL` without value). Calls with value SHOULD fail.
- The accounts have no code: `EXTCODESIZE` is 0 and `EXTCODEHASH` follows the chain's rule for precompiles (on
  HyperEVM, `eth_getCode` returns `0x`).

## 4. Precompile reference

Addresses, input and output types are those of Hyperliquid's `L1Read.sol` (attached to the "Interacting with
HyperCore" page of the Hyperliquid docs). "Verified" means the encoding and units were checked against HyperEVM
mainnet by this repository's conformance suite and golden vectors; "convention" means Hyperliquid's usual integer
convention, not independently verified here (see open question Q9).

| Address | Name | Input | Output | Units |
|---|---|---|---|---|
| `0x0800` | position | `(address user, uint16 perp)` | `Position{int64 szi, uint64 entryNtl, int64 isolatedRawUsd, uint32 leverage, bool isIsolated}` | szi in 10^-szDecimals of the asset; USD fields in 10^-6 (convention) |
| `0x0801` | spotBalance | `(address user, uint64 token)` | `SpotBalance{uint64 total, uint64 hold, uint64 entryNtl}` | total/hold in 10^-weiDecimals of the token (convention). `token` also accepts outcome asset ids `100000000 + outcome * 10 + side` |
| `0x0802` | userVaultEquity | `(address user, address vault)` | `UserVaultEquity{uint64 equity, uint64 lockedUntilTimestamp}` | equity USD 10^-6; timestamp in ms (convention) |
| `0x0803` | withdrawable | `(address user)` | `Withdrawable{uint64 withdrawable}` | USD 10^-6 (convention) |
| `0x0804` | delegations | `(address user)` | `Delegation[]{address validator, uint64 amount, uint64 lockedUntilTimestamp}` | amount in HYPE wei of HyperCore (convention) |
| `0x0805` | delegatorSummary | `(address user)` | `DelegatorSummary{uint64 delegated, uint64 undelegated, uint64 totalPendingWithdrawal, uint64 nPendingWithdrawals}` | as above |
| `0x0806` | markPx | `(uint32 perp)` | `uint64` | **price = raw / 10^(6 - szDecimals)** (verified) |
| `0x0807` | oraclePx | `(uint32 perp)` | `uint64` | same as markPx (verified) |
| `0x0808` | spotPx | `(uint32 spot)` | `uint64` | **price = raw / 10^(8 - base token szDecimals)** (verified). Also accepts outcome asset ids |
| `0x0809` | l1BlockNumber | empty | `uint64` | HyperCore block height (verified) |
| `0x080a` | perpAssetInfo | `(uint32 perp)` | `PerpAssetInfo{string coin, uint32 marginTableId, uint8 szDecimals, uint8 maxLeverage, bool onlyIsolated}` | verified |
| `0x080b` | spotInfo | `(uint32 spot)` | `SpotInfo{string name, uint64[2] tokens}` | tokens = [base, quote] (verified) |
| `0x080c` | tokenInfo | `(uint32 token)` | `TokenInfo{string name, uint64[] spots, uint64 deployerTradingFeeShare, address deployer, address evmContract, uint8 szDecimals, uint8 weiDecimals, int8 evmExtraWeiDecimals}` | verified |
| `0x080d` | tokenSupply | `(uint32 token)` | `TokenSupply{uint64 maxSupply, uint64 totalSupply, uint64 circulatingSupply, uint64 futureEmissions, UserBalance[] nonCirculatingUserBalances}` | token wei (convention) |
| `0x080e` | bbo | `(uint32 asset)` | `Bbo{uint64 bid, uint64 ask}` | asset = perp index, or 10000 + spot index; prices scaled as markPx / spotPx (verified for perp 0 and spot 107) |
| `0x080f` | accountMarginSummary | `(uint32 perpDexIndex, address user)` | `AccountMarginSummary{int64 accountValue, uint64 marginUsed, uint64 ntlPos, int64 rawUsd}` | USD 10^-6 (convention) |
| `0x0810` | coreUserExists | `(address user)` | `CoreUserExists{bool exists}` | |
| `0x0811` | borrowLendUserState | `(address user, uint64 token)` | `BorrowLendUserTokenState{BasisAndValue borrow, BasisAndValue supply}` | |
| `0x0812` | borrowLendReserveState | `(uint64 token)` | `BorrowLendReserveState{uint64 borrowYearlyRateBps, ... uint64 totalBorrowed}` (8 fields) | rates in bps |
| `0x0813` | position2 | `(address user, uint32 perp)` | `Position` | as position; 32-bit perp index |
| `0x0814` | outcomeStatus | `(uint32 outcome)` | `OutcomeStatus{uint8 status, uint64 settledValue, uint32 question}` | settledValue: 1e8 = 1.0 |

Notes:

- The decimal convention depends on `szDecimals`, an asset parameter. Consumers SHOULD read it (`perpAssetInfo`,
  `tokenInfo`) or pin it and monitor it. Worked examples from HyperEVM mainnet: BTC (perp 0, szDecimals 5) raw mark
  `475530` = 47,553.0; ETH (perp 1, szDecimals 4) raw `144930` = 1,449.30; HYPE/USDC (spot 107, HYPE szDecimals 2)
  raw `57702000` = 57.702000.
- `position` takes a `uint16` perp index; `position2` takes `uint32`. Both MUST be supported for compatibility.
- A minimum viable first release MAY implement a subset (section 13, Q1). The recommended first subset is the
  market-data group: `markPx`, `oraclePx`, `spotPx`, `l1BlockNumber`, `perpAssetInfo`, `spotInfo`, `tokenInfo`,
  `bbo`. A precompile that is not implemented MUST behave like an empty account (succeed with empty output) or fail;
  it MUST NOT return zeros.

## 5. Which HyperCore state a read reflects

HyperEVM's documented rule: values "match the latest HyperCore state when the EVM block is constructed". On Elysium:

- **S1 (snapshot per block).** Every Elysium block MUST be associated with exactly one HyperCore snapshot, identified
  by a HyperCore block number `H(b)`. Every read in block `b` MUST return the state of HyperCore as of `H(b)`.
- **S2 (consistency in a block).** Consequently all reads within one transaction and across all transactions of one
  Elysium block are mutually consistent: two calls to `markPx(0)` in the same block return the same value, and
  `l1BlockNumber()` returns `H(b)` throughout the block. (Conformance C11.)
- **S3 (monotonicity).** `H(b)` MUST be non-decreasing in the Elysium block number. (Conformance C12.)
- **S4 (attribution).** `l1BlockNumber()` MUST return `H(b)`, so any contract can attribute a value to a HyperCore
  block and compare it across chains (HyperEVM exposes the same number).

A snapshot MAY be shared by several consecutive Elysium blocks (HyperCore produced no new block, or the feed is
delayed: section 6).

## 6. Freshness, staleness and a delayed feed

Elysium's sequencer produces blocks independently of HyperCore. The HyperCore view it can attach to a block is at best
as recent as its connection to HyperCore. HyperCore produced roughly 13 blocks per second in our sample.

- **F1 (bound).** The chain SHOULD publish a freshness bound: in normal operation `H(b)` lags the HyperCore head at the
  time block `b` is produced by at most `MAX_LAG` HyperCore blocks and `MAX_AGE` seconds. (Conformance C13 measures the
  lag against a reference HyperEVM node.)
- **F2 (expose age).** Because the bound can be violated (outage, network partition, sequencer restart), the chain
  SHOULD expose the snapshot's HyperCore timestamp, so contracts can compute the age of the data themselves
  (section 10). `l1BlockNumber` alone gives ordering, not age.
- **F3 (delayed feed: serve stale, do not revert).** When the HyperCore view is delayed, precompiles SHOULD keep
  serving the last snapshot (monotonicity holds) rather than revert. Reverting would make every dependent contract
  fail at once, including those that would rather act on slightly old data (for example a liquidation with a wider
  margin, or a withdrawal that does not depend on price). Contracts that require fresh data check the age (F2) and
  revert themselves. A chain MAY additionally offer a strict variant (section 10) that reverts beyond a chain-defined
  age.
- **F4 (no rollback).** Once a snapshot has been used in a block, a later block MUST NOT use an older one (S3), even
  after a sequencer failover.

## 7. Determinism and fraud proofs

This is the part with no HyperEVM precedent, and the one that decides the design.

Elysium is an optimistic rollup. Its state transition is a pure function of the previous state and the chain's
inputs, which are the sequencer's batches and the delayed inbox messages, both recorded on HyperEVM. Validators (and,
in a dispute, the one-step proof machinery) re-execute blocks from those inputs; the only other data available to
the replay is the preimage oracle (data identified by its hash). Therefore:

- **D1.** Every value a HyperCore read precompile returns MUST be derivable from the chain's inputs and state. A
  precompile that asks a live HyperCore node at execution time is not re-executable: a validator replaying the block
  later gets different data and cannot agree with the sequencer.
- **D2.** As a consequence, an `eth_call` at a past Elysium block MUST return the value that was served in that block.
  (Conformance D01, level 2. HyperEVM's public RPC does not satisfy this: it answers past-block reads with the current
  HyperCore state; see docs/CONFORMANCE.md.)

How the values become inputs is the main design choice. Four options for a Nitro chain, which can be combined:

### Option A: parent-chain anchored snapshots (delayed messages from HyperEVM)

A system contract on HyperEVM reads the precompiles there (exactly what `HyperCoreBeacon` does) and enqueues the
snapshot into Elysium's delayed inbox, either as a retryable to a system address or, better, as a new message kind
that ArbOS consumes directly (no retryable fees, no redeem). ArbOS records the snapshot in its state; the precompiles
serve from that state.

- Trust: HyperEVM consensus plus the Orbit bridge. The sequencer cannot choose the values; it can only delay them
  (and force inclusion bounds that). This is the trust of the relay in this repository, minus the pusher.
- Determinism: by construction (delayed messages are inputs).
- Freshness: one delayed-inbox transit (tens of seconds); the snapshot's HyperCore block is the one HyperEVM saw when
  the system transaction executed.
- Coverage: what the system contract pushes. Market data (prices, metadata) fits; per-user state (balances,
  positions) for arbitrary users does not, since it cannot be enumerated in advance.
- Cost: HyperEVM gas per snapshot, paid once for the whole chain.

### Option B: sequencer-attested snapshots in batches

The sequencer, when it opens an Elysium block, inserts an internal transaction carrying the HyperCore snapshot for
that block: `H(b)`, its timestamp, and the market data (or a diff from the previous snapshot). This is analogous to
how ArbOS already records parent-chain block information in each block through its start-block internal
transaction. Being in the batch, the snapshot is an input; validators replay it.

- Trust: the sequencer chooses the values. Validators can check that the rules were followed (S3, encoding), not
  that the values are HyperCore's, because HyperCore state is not provable on HyperEVM. A malicious or faulty
  sequencer could serve wrong prices that the fraud proof system would accept.
- Mitigation: anchor with Option A. When an anchored snapshot for HyperCore block `X` arrives through the delayed
  inbox and a sequencer-attested snapshot for the same `X` exists, a mismatch is a provable fault (the chain can
  flag it on chain, halt the feed, or penalise). Since HyperEVM only sees the HyperCore blocks it happens to observe,
  anchoring is a sampling check, not a proof of every value (open question Q4).
- Freshness: per Elysium block.
- Cost: batch data per block; prices change almost every HyperCore block, so diffs and compression matter. Order of
  magnitude: a few hundred assets x 3 prices x 8 bytes is a few KB per block before compression.

### Option C: read log (lazy witness) for per-user state

For reads that cannot be snapshotted globally (`position`, `spotBalance`, `withdrawable`, ...), the sequencer serves
each read from its HyperCore view **at `H(b)`** and records `(precompile, input, output)` in a per-block read log that
is part of the batch. The replay consumes the log in order; a read missing from the log is a fault. Trust is the
sequencer's, as in Option B, and the anchoring argument applies only to what HyperEVM can also observe. The log's
size MUST be charged in gas (section 8), since it is data the chain must post.

### Option D: userland relay (this repository)

No chain change: a beacon on HyperEVM, retryable tickets, a relay contract. Same trust as Option A plus the pusher's
timing, higher latency, a per-push cost, and no native addresses (the `HyperCoreReader` interface hides the
difference). Useful now, and as an independent cross-check later.

### Recommendation

A staged path that keeps the ABI identical at every stage, so that only the freshness and trust properties change
(which is why `l1BlockNumber` and the snapshot timestamp must be exposed from day one):

1. Option A for market data at a fixed cadence: native addresses, no pusher, no per-application cost, HyperEVM-level
   trust.
2. Option B on top, for per-block freshness, with Option A snapshots as anchors and a published policy for a
   mismatch.
3. Option C for per-user state, if there is demand, with the read log priced in gas.

## 8. Gas schedule

- **G1.** HyperEVM documents `2000 + 65 * (input_len + output_len)` gas per call. Elysium SHOULD use the same formula
  (or a lower one) so that gas caps written for HyperEVM stay valid. Measured on HyperEVM mainnet (from inside a
  contract, including the CALL overhead): `l1BlockNumber` 2,708; `markPx` / `oraclePx` / `spotPx` 3,766; `bbo` 4,830;
  `spotInfo(107)` 9,081; `perpAssetInfo` 11,206; `tokenInfo(150)` 19,712. These are below the documented formula,
  which therefore behaves as an upper bound.
- **G2.** A scalar read MUST cost less than 30,000 gas including the CALL overhead (the cap that
  `HyperCorePrecompiles.SCALAR_GAS` forwards; conformance C14), and a struct read less than 250,000
  (`STRUCT_GAS`).
- **G3.** Under Option C the gas MUST also cover the data the read adds to the batch (a per-byte charge comparable to
  calldata).
- **G4.** Precompile addresses SHOULD be warm (EIP-2929) like other precompiles.

## 9. Failure behaviour

- **E1.** An unknown index, an unknown user where the precompile cannot answer, or malformed input (wrong length,
  values out of range) MUST make the call fail. It MUST NOT return zeros or a default struct: a zero price is
  indistinguishable from a real value to a careless consumer. (Conformance C08, C09.)
- **E2.** A failure MUST be contained in the call frame: the caller receives `success = false` and continues.
  HyperEVM consumes all gas forwarded to a failing precompile; Elysium MAY do the same (contracts written for
  HyperEVM already cap the gas they forward) but SHOULD prefer consuming only the precompile's own cost. (C10.)
- **E3.** A user with no state (no position, no balance) is not a failure: the call succeeds with zero fields, as on
  HyperEVM.

## 10. Proposed extension: feed metadata

Not present on HyperEVM; proposed for Elysium at an address outside `0x800`-`0x8ff` to be chosen by Kinetiq
(written `FEED_INFO` here):

```
FEED_INFO, input empty, output (uint64 l1BlockNumber, uint64 l1TimestampMs, uint64 snapshotSince, uint8 source)
  l1BlockNumber  H(b), equal to l1BlockNumber()
  l1TimestampMs  HyperCore block timestamp of H(b), in milliseconds
  snapshotSince  the first Elysium block that used this snapshot (staleness in blocks = block.number - snapshotSince)
  source         1 = anchored (Option A), 2 = sequencer-attested (Option B), 3 = both, matching
```

With it, a consumer computes the age of any read as `block.timestamp * 1000 - l1TimestampMs`, which is what
`HyperCoreReader.Reading.observedAt` approximates today. A strict variant MAY be offered (same output, but failing
when the age exceeds the chain's published `MAX_AGE`).

## 11. CoreWriter (writes): out of scope

HyperEVM's `CoreWriter` (`0x3333333333333333333333333333333333333333`, `sendRawAction(bytes)`, actions encoded as
version byte + 3-byte action id + ABI arguments; limit orders, vault transfers, staking, spot sends, ...) lets
HyperEVM contracts act on HyperCore. HyperEVM delays some actions by a few seconds and executes them as HyperCore
transactions.

On Elysium, writes would need a path from Elysium back to HyperCore: Elysium's outbox is optimistic (withdrawals
finalise after the challenge period), so a native `CoreWriter` would either inherit that delay or need a fast,
trusted path. This proposal does not specify writes. A future specification SHOULD keep the HyperEVM encoding and
address if it adds them, and MUST define what happens when the action fails on HyperCore after the Elysium
transaction succeeded.

## 12. Security considerations

- **Price manipulation by timing.** Any feed that a party can update at a moment of its choosing (a permissionless
  pusher, a sequencer choosing `H(b)`) lets that party pick among real values. Consumers SHOULD bound age and use
  mark/oracle prices rather than last trades. The relay's `minInterval` and `firstAfter` exist for this reason.
- **Stale-but-valid data.** F3 keeps the chain live at the cost of possible staleness. Consumers must check age (F2).
- **Decimals.** `szDecimals` can change (asset parameter). Hard-coded scaling SHOULD be monitored.
- **Gas griefing.** A failing precompile that consumes all forwarded gas can be used to exhaust a caller's gas if
  the caller forwards everything; libraries MUST cap the gas (as `HyperCorePrecompiles` does).
- **Index confusion.** Perp, spot, token and bbo asset indexes are distinct spaces (`bbo` uses 10000 + spot index for
  spot). Outcome asset ids overlay `spotPx`/`spotBalance` above 100,000,000.
- **Sequencer equivocation (Options B, C).** Without anchoring, a sequencer can serve wrong values that validators
  accept. Anchoring makes some faults provable; a published policy for a detected fault is required.

## 13. Open questions for Kinetiq

1. **Scope of a first release.** Market data only (`0x806`-`0x80e` subset), or user state too?
2. **Which option(s)** of section 7, and with what anchoring policy?
3. **Freshness bound.** What `MAX_LAG` / `MAX_AGE` can Elysium's sequencer commit to, and how is a violation exposed?
4. **Anchoring coverage.** HyperEVM observes only some HyperCore blocks. How would anchored and attested snapshots be
   matched (same `H`), and what happens on a mismatch (flag, halt, slash)?
5. **Delayed-inbox latency.** What is Elysium's delayed-sequencer policy (how many HyperEVM blocks behind the head
   are delayed messages read)? It bounds Option A's freshness and the relay's transit.
6. **Address for the extension** (section 10), outside `0x800`-`0x8ff`.
7. **Gas formula.** Adopt HyperEVM's documented formula as is?
8. **Failure gas.** Consume all forwarded gas (HyperEVM-identical) or only the precompile's cost?
9. **Units of the user-state precompiles** (`position`, `spotBalance`, `withdrawable`, `accountMarginSummary`,
   `userVaultEquity`, `delegations`): confirm with Hyperliquid and document them, ideally with golden vectors.
10. **Builder-deployed perp dexs (HIP-3).** Index spaces and `perpDexIndex` handling.
11. **Testnet.** Will an Elysium testnet mirror HyperCore testnet, with the same indexes as HyperEVM testnet?
12. **Upgrade signalling.** How will contracts know the feature is live (block number, ArbOS version, or just the
    presence probe on `0x809`)?

## 14. Conformance

[docs/CONFORMANCE.md](CONFORMANCE.md) maps these requirements to tests: C01-C04 (encodings), C05-C07 (decoding and
decimals), C08-C10 (failure), C11 (S2), C12 (S3), C13 (F1), C14 (G2), D01 (D2). The suite runs against any RPC and
skips cleanly where the precompiles are absent.
