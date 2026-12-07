# elysium-hypercore

HyperCore state on Elysium: a proposed native read interface, a conformance suite to verify an implementation of it,
and a reference relay that applications can use until it exists.

> **Status.** This repository is a proposal and a reference implementation. It is not affiliated with, endorsed by or
> reviewed by Kinetiq (Elysium) or Hyperliquid. The contracts are unaudited. The relay is generic reference code
> derived from infrastructure the HERMES team runs; nothing here is a deployment, and no addresses of ours are listed.

---

## Contents

- [The problem](#the-problem)
- [Two paths](#two-paths)
- [Repository layout](#repository-layout)
- [Path A: native reads on Elysium](#path-a-native-reads-on-elysium)
- [Path B: the relay](#path-b-the-relay)
  - [Architecture](#architecture)
  - [A retryable ticket, end to end](#a-retryable-ticket-end-to-end)
  - [Address aliasing](#address-aliasing)
  - [Failure modes](#failure-modes)
  - [Cost model](#cost-model)
  - [Latency](#latency)
- [Trust model](#trust-model)
- [Migration: relay today, native tomorrow, no code change](#migration-relay-today-native-tomorrow-no-code-change)
- [Quick start](#quick-start)
- [Verified facts and measurements](#verified-facts-and-measurements)
- [Sources](#sources)

---

## The problem

Hyperliquid runs two execution environments under one consensus (HyperBFT):

- **HyperCore**: the native order books, perps, spot, vaults, staking. Its state (mark and oracle prices, balances,
  positions, margin) is what traders and liquidators act on.
- **HyperEVM**: an EVM chain whose contracts read HyperCore state **synchronously** through read precompiles at
  `0x0000000000000000000000000000000000000800` and up (`markPx`, `oraclePx`, `spotPx`, `position`, `spotBalance`,
  `l1BlockNumber`, ...), and write to it through the `CoreWriter` system contract.

**Elysium** (Kinetiq) is an Arbitrum Orbit chain (chain id `99901`, HYPE as gas, public RPC
`https://rpc.elysium.kinetiq.xyz`) whose **parent chain is HyperEVM**. An Elysium contract that wants a HyperCore
price today has no native way to get it:

```
$ cast call 0x0000000000000000000000000000000000000809 0x --rpc-url https://rpc.elysium.kinetiq.xyz
0x                                   # empty account: the call "succeeds" with no data

$ cast call 0x0000000000000000000000000000000000000809 0x --rpc-url https://rpc.hyperliquid.xyz/evm
0x000000000000000000000000000000000000000000000000000000004a76bfe1   # HyperCore block 1,249,296,353
```

Any Elysium application that settles against Hyperliquid prices, mirrors HyperCore balances, or checks a user's
HyperCore position needs that state on Elysium, with a known freshness and a known trust model.

## Two paths

| | **A. Native precompiles on Elysium** | **B. Relay from HyperEVM** |
|---|---|---|
| Where the read happens | in Elysium's execution, from data the chain itself ingests | on HyperEVM, inside a transaction, through HyperEVM's precompiles |
| How it reaches Elysium | part of Elysium's own inputs (see [SPEC](docs/SPEC.md#7-determinism-and-fraud-proofs)) | an Orbit retryable ticket through Elysium's Inbox on HyperEVM |
| Who must act | Kinetiq (a Nitro change) | anyone (contracts in this repository) |
| Freshness | per Elysium block (proposal) | one parent-to-child transit (tens of seconds) |
| Cost to applications | gas of the read only | parent gas + child gas per push, paid by a pusher |
| Coverage | every precompile, any index, any user | the feeds a beacon is configured to push (prices) |
| Trust | the chain's own rules | the beacon's code + HyperEVM + the Orbit bridge |

This repository serves both:

1. **[docs/SPEC.md](docs/SPEC.md)**: the proposed native interface: the same addresses and ABIs as HyperEVM, plus the
   semantics an Orbit chain must pin down (which HyperCore block a read reflects, freshness, consistency inside a
   block, behaviour when the feed is delayed, determinism for fraud proofs, gas) and open questions for Kinetiq.
2. **[docs/CONFORMANCE.md](docs/CONFORMANCE.md)**: a Foundry suite that checks an implementation through any RPC,
   with golden vectors recorded from HyperEVM mainnet. It passes against HyperEVM today.
3. **`src/relay/`**: a generic relay (Path B), usable now. Operations: [docs/OPERATING.md](docs/OPERATING.md);
   costs: [docs/COSTS.md](docs/COSTS.md).
4. **`src/reader/`**: `HyperCoreReader`, one interface over both paths: native when the chain has it, relay otherwise.
   Applications written against it move to native reads with **no code change**.

## Repository layout

```
src/
  lib/HyperCorePrecompiles.sol   addresses, L1Read ABI types, gas-capped typed calls, presence detection
  lib/HyperCoreUnits.sol         raw price -> 18-decimal conversions (perp: 6 - szDecimals, spot: 8 - szDecimals)
  lib/Feeds.sol                  64-bit feed ids: kind (mark/oracle/spot) << 32 | index
  lib/AddressAlias.sol           Nitro's parent-to-child address alias
  interfaces/                    IHyperCoreReader, IHyperCoreRelay, IInbox
  reader/HyperCoreRead.sol       backend selection and reads, as an internal library
  reader/HyperCoreReader.sol     the same as a deployable contract
  relay/HyperCoreBeacon.sol      HyperEVM side: reads precompiles, sends one retryable ticket per push
  relay/HyperCoreRelay.sol       Elysium side: aliased-sender check, ordering, bounded history ring, views
  examples/PriceConsumerExample.sol
test/
  unit/                          relay, beacon, reader, end to end (beacon -> inbox -> auto-redeem -> relay -> reader)
  conformance/                   the conformance suite (remote and mock backends), golden vectors, vector recorder
  fork/                          beacon against the real Elysium Inbox on a local HyperEVM fork (opt-in)
  mocks/                         MockHyperCore (precompile stand-in), MockInbox, RetryableHarness
script/
  install-deps.sh                pinned forge-std, no submodules
  pusher/                        reference pusher (TypeScript, viem) and a local two-anvil end-to-end run
docs/
  SPEC.md  CONFORMANCE.md  OPERATING.md  COSTS.md
```

## Path A: native reads on Elysium

The proposal in one paragraph: expose the HyperCore read precompiles on Elysium **at the same addresses with the same
input and output encodings as HyperEVM** (`0x...0800` to `0x...0814`, raw ABI input without a selector, raw ABI
output), so that every contract, library and audit written for HyperEVM works unchanged; and specify what HyperEVM
leaves implicit but an optimistic rollup cannot: every value a precompile returns must be **part of the chain's
inputs** (sequenced data or a delayed message), so that a validator re-executing an Elysium block gets the answer the
sequencer got. The full specification, the options for making the values chain inputs on Nitro, their trade-offs and
the open questions are in [docs/SPEC.md](docs/SPEC.md).

A finding that motivates the determinism requirement: on HyperEVM's public RPC, an `eth_call` to a read precompile
at a **past** block returns the **current** HyperCore state (conformance test D01 records this). HyperEVM can live
with that because its validators execute HyperCore and HyperEVM together; an Orbit chain, whose blocks are re-executed
from inbox data by validators and in fraud proofs, cannot.

## Path B: the relay

### Architecture

```mermaid
flowchart LR
    subgraph HC[HyperCore]
        S[(order books, oracle, accounts)]
    end
    subgraph HE[HyperEVM - parent chain]
        P[read precompiles 0x806 0x807 0x808 0x809]
        B[HyperCoreBeacon]
        I[Elysium Inbox and Bridge]
    end
    subgraph EL[Elysium - child chain]
        R[HyperCoreRelay]
        RD[HyperCoreReader]
        A[applications]
    end
    PU((pusher EOA)) -- "push(gasLimit, maxFeePerGas, refundTo) + value" --> B
    S -. "same consensus, read synchronously" .-> P
    B -- staticcall --> P
    B -- "createRetryableTicket(relay, update(...))" --> I
    I == "delayed message, sequenced by Elysium" ==> R
    R -- "latest / at / firstAfter" --> RD
    RD --> A
```

The same, one line per hop:

```
pusher --tx--> Beacon.push (HyperEVM)
                 |  read feeds + l1BlockNumber via precompiles        values fixed here, by HyperEVM consensus
                 |  data = abi.encodeCall(relay.update, (feeds, values, l1Block, readAt))
                 '--> Inbox.createRetryableTicket{value: submission + gasLimit * maxFeePerGas}
                         '--> Bridge.enqueueDelayedMessage(kind = submit retryable, sender = alias(beacon))
Elysium's sequencer reads the delayed inbox
  -> ArbitrumSubmitRetryableTx (type 0x69): deposit, fees, escrow, ticket id
  -> auto-redeem ArbitrumRetryTx: relay.update(...) with msg.sender = alias(beacon)
       -> per feed: skip if stale / zero / malformed, else write ring slot + counter
applications -> HyperCoreReader.markPx(perp) -> relay.latest(feed) -> (value, l1Block, readAt)
```

**Beacon** ([`src/relay/HyperCoreBeacon.sol`](src/relay/HyperCoreBeacon.sol)). Holds a list of up to 32 feeds (mark,
oracle or spot price by HyperCore index). `push` reads every feed and `l1BlockNumber` in the same transaction,
encodes one `update` call and creates one retryable ticket with exactly the deposit the Inbox requires; any excess
`msg.value` is returned on HyperEVM. It enforces a child gas floor (`gasBase + gasPerFeed * n`) and a fee-cap floor
so that an honest push is auto-redeemable, an optional minimum interval between pushes, and either an allow-list of
pushers or permissionless pushing with an optional fee. A pusher chooses **when** a reading is taken, never **what**
it says.

**Relay** ([`src/relay/HyperCoreRelay.sol`](src/relay/HyperCoreRelay.sol)). Accepts `update` only from
`alias(beacon)`. Per feed it stores a reading `{value, l1Block, readAt, arrivedAt}` (one 32-byte slot) only if it is
strictly newer in HyperCore blocks and not older in read time than the last one, in a ring of `capacity` readings.
It never reverts on data, only on an unauthorised caller or a malformed message (see [failure modes](#failure-modes)).
Views: `latest`, `at(index)`, `firstAfter(t)` (binary search over the retained window, with a flag telling whether
the result is provably the first reading after `t`), `latestMessage`.

### A retryable ticket, end to end

A retryable ticket is Arbitrum's parent-to-child message with built-in gas payment and a retry window. For Elysium
the parent chain is HyperEVM and the currency is HYPE on both sides (a native-currency Inbox: the deposit is
`msg.value`).

**1. Creation on the parent chain.** The beacon calls

```solidity
inbox.createRetryableTicket{value: deposit}(
    to,                     // the relay on Elysium
    l2CallValue,            // 0: the relay receives no HYPE
    maxSubmissionCost,      // >= (1400 + 6 * data.length) * block.basefee   (checked by the Inbox)
    excessFeeRefundAddress, // where unused fees go, ON ELYSIUM
    callValueRefundAddress, // beneficiary: gets l2CallValue back if the ticket expires or is cancelled
    gasLimit,               // child gas for the redeem (intrinsic + calldata + execution)
    maxFeePerGas,           // child fee cap per gas
    data                    // abi.encodeCall(relay.update, ...)
);
```

The Inbox reverts unless `msg.value >= maxSubmissionCost + l2CallValue + gasLimit * maxFeePerGas` and
`maxSubmissionCost >= calculateRetryableSubmissionFee(data.length, block.basefee)`. It aliases a refund address that is
a contract on the parent chain, records the message in the Bridge's delayed inbox with the **aliased** sender, emits
`InboxMessageDelivered(messageNum, data)` and returns `messageNum`.

**2. Submission on the child chain.** When Elysium's sequencer processes the delayed message it executes an
`ArbitrumSubmitRetryableTx` (transaction type `0x69`; its hash is the **ticket id**). ArbOS (Nitro,
`arbos/tx_processor.go`):

- mints the deposit to the aliased sender's account on Elysium;
- charges the actual submission fee `(1400 + 6 * len) * parentBaseFee` and immediately refunds
  `maxSubmissionCost - submissionFee` to `excessFeeRefundAddress`;
- escrows `l2CallValue` (zero here);
- creates the retryable (lifetime one week) and emits `TicketCreated`;
- if `maxFeePerGas >= childBaseFee`, `gasLimit >= 21,000` and the funds cover `gasLimit * maxFeePerGas`, it charges
  `gasLimit * childBaseFee`, refunds `(maxFeePerGas - childBaseFee) * gasLimit` to `excessFeeRefundAddress` at once,
  and **schedules the auto-redeem** in the same block; otherwise it refunds the gas escrow and **schedules nothing**
  (the ticket waits for a manual redeem).

**3. Auto-redeem.** An `ArbitrumRetryTx` calls `to` with `data` and `gasLimit` gas, with `msg.sender = alias(beacon)`.
Afterwards ArbOS refunds the unused gas `(gasLimit - gasUsed) * childBaseFee` to `excessFeeRefundAddress`. If the call
**succeeded**, the retryable is deleted and the submission fee is refunded as well. If it **reverted**, the ticket stays
in the retryable buffer.

**4. Manual redeem, expiry.** Anyone can call `ArbRetryableTx(0x6E).redeem(ticketId)` while the ticket lives (one week
from creation, extendable with `keepalive`); the redeemer donates the gas. On expiry or `cancel` (by the beneficiary)
`l2CallValue` goes to `callValueRefundAddress`.

Where the money ends up, for a successful auto-redeem:

```
msg.value (HyperEVM) = submission + gasLimit * maxFeePerGas  (+ push fee; any excess is returned by the beacon)
                         |
                         v  deposit minted on Elysium to alias(beacon)
   submission fee                            -> refunded to refundTo once the redeem succeeds
   gasLimit * (maxFeePerGas - childBaseFee)  -> refunded to refundTo at submission
   gasUsed * childBaseFee                    -> paid to the network: the real child-chain cost
   (gasLimit - gasUsed) * childBaseFee       -> refunded to refundTo after the redeem
```

The **escrow is large and the true cost is small**, and the difference accumulates on the pusher's address **on
Elysium**, while the pusher pays on HyperEVM. See [docs/COSTS.md](docs/COSTS.md) and
[docs/OPERATING.md](docs/OPERATING.md#2-refunds-land-on-the-child-chain).

### Address aliasing

Every message the Inbox records carries `sender + 0x1111000000000000000000000000000000001111 (mod 2^160)` as its
sender. Without it, a contract on the parent chain could impersonate an unrelated child-chain contract that happens to
share its address (same deployer, same nonce). The relay therefore stores `sender = alias(beacon)` and compares
`msg.sender` with it. `test/unit/HyperCoreRelay.t.sol` checks known vectors (including the wrap modulo 2^160), the
round trip, and that the **unaliased** beacon address is refused; `test/unit/EndToEnd.t.sol` checks that a ticket
created by any other parent-chain contract through the same Inbox is refused.

### Failure modes

| Failure | What happens | How this design handles it |
|---|---|---|
| `maxFeePerGas` below Elysium's base fee at submission | no auto-redeem; the gas escrow is refunded; the ticket is redeemable by anyone for a week | beacon fee floor; the pusher sets the cap at a multiple of the observed base fee; the relay skips stale (and, optionally, late) readings, so a ticket redeemed by hand later cannot overwrite newer data |
| `gasLimit` too low (the redeem runs out of gas) | the redeem reverts; the ticket stays redeemable | beacon gas floor sized from the relay's measured worst case (`test_floorCoversWorstCase_32feeds`) |
| The relay reverts on data (e.g. out of order) | the ticket would stay redeemable, and someone could land it later at a time of their choosing | the relay never reverts on data; it skips with a reason (`ReadingSkipped`, `MessageSkipped`) and the ticket is consumed |
| Tickets redeemed out of order | an older reading arrives after a newer one | per-feed monotonicity: older or equal HyperCore blocks are skipped |
| A precompile read fails on HyperEVM (bad index) | `push` reverts; nothing is sent | a partial message is never sent |
| The parent RPC reports an error for a transaction that is mined | double sends, or lost tracking | the pusher tracks by nonce and by locally computed hash ([OPERATING](docs/OPERATING.md#3-node-quirks-track-by-nonce-not-by-the-rpcs-answer)) |
| The sequencer does not process the delayed inbox | readings stop arriving | consumers' age checks; force inclusion through the parent chain after the chain's delay window |

### Cost model

Per push of `n` feeds (formulas; measured gas from this repository's tests; illustrative fee levels):

```
parentCost = parentGasUsed(push)                * parentGasPrice
childCost  = childGasUsed(update, n)            * childBaseFee
escrow     = (1400 + 6 * L(n)) * parentBaseFee  + gasLimit * maxFeePerGas        L(n) = 196 + 64 n bytes
refunded on Elysium after a successful redeem = escrow - childCost
```

| measured in this repository (gas) | 1 feed | 6 feeds | 32 feeds |
|---|---|---|---|
| relay `update` execution, first message (every slot new) | 72,543 | 313,395 | 1,565,849 |
| ... ring filling (ring slot new, counter reused) | 40,977 | 209,499 | 1,086,003 |
| ... ring wrapped (every slot reused) | 23,877 | 106,899 | 538,965 |
| child total incl. intrinsic and calldata: first / filling / wrapped | | 338,550 / 232,160 / 129,885 | 1,595,006 (first) |
| parent `push()` execution against the real Elysium Inbox (local fork) | | 142,342 | |

For example, at a parent base fee of 0.1 gwei and a child base fee of 0.5 gwei, a 6-feed push in steady state costs
about 165,000 x 0.1 gwei + 130,000 x 0.5 gwei = 0.0000165 + 0.000065 = **~0.00008 HYPE**, while it escrows
`gasLimit * maxFeePerGas` (0.000675 HYPE at 450,000 gas and 1.5 gwei) plus a submission fee of
(1400 + 6 x 580) x 0.1 gwei = 488 gwei, nearly all of it refunded on Elysium. The fee levels are illustrative. [docs/COSTS.md](docs/COSTS.md) derives the formulas, explains
each term, lists how to cut them (packing, pushing only the feeds that moved, dropping per-feed events), and why
native reads remove the line item.

### Latency

```
t0  the pusher sends push()                    HyperEVM small blocks: about one per second
t1  push() included; the message is in the delayed inbox
t2  Elysium's sequencer picks the delayed message up   (node policy: delayed messages are read a configured
                                                         number of parent blocks behind the head)
t3  submission and auto-redeem execute in one Elysium block; relay.arrivedAt = t3
```

`readAt` (HyperEVM time of the read) and `arrivedAt` (Elysium time of storage) are stored with every reading, so
transit is measurable on chain (`arrivedAt - readAt`). In our observation it is in the tens of seconds on Elysium; it is
dominated by the sequencer's delayed-inbox policy, not by gas. A consumer must therefore treat a relayed price as at
least one transit old and set its own maximum age (`HyperCoreRead.requireFresh`). Native reads remove the transit.

## Trust model

- **Relay.** A reading in the relay is exactly as trustworthy as (1) HyperEVM's precompiles (HyperBFT consensus over
  HyperCore and HyperEVM), (2) the beacon's code and configuration (which feeds, which relay), and (3) the Orbit bridge
  (Inbox, Bridge, Elysium's sequencer and validators). The pusher is **not** trusted for values: it cannot choose
  them, only the moment of the read. With a permissionless beacon the residual power is timing, bounded by
  `minInterval` and by the consumers' age checks. The beacon owner can change feeds and floors, not values. The relay
  has no owner.
- **Native (Path A).** Reads become facts of Elysium's own state transition. How much is trusted depends on how the
  values enter the chain ([SPEC, determinism](docs/SPEC.md#7-determinism-and-fraud-proofs)): values carried by
  delayed messages from a HyperEVM system contract inherit HyperEVM's consensus (like the relay, without the pusher);
  values attested by the sequencer in its batches are as trustworthy as the sequencer unless anchored.

## Migration: relay today, native tomorrow, no code change

```
            today (Elysium without precompiles)          after the upgrade (native reads)
app  --->  HyperCoreReader.markPx(0)                     HyperCoreReader.markPx(0)          (same deployment)
              | staticcall 0x809 -> 0 bytes                 | staticcall 0x809 -> 32 bytes
              v                                             v
           relay.latest(feed)                            staticcall 0x806 (perp)
           -> {value, l1Block, readAt, Relay}            -> {value, l1Block, block.timestamp, Native}
```

`HyperCoreReader` probes `l1BlockNumber` (0x809) on every call with a bounded gas cap. On a chain without the
precompile the probe returns no data and the relay serves the read; once the chain exposes the precompile, the same
deployment serves native reads. The probe costs nothing extra on the native path (its result is the `l1Block` the
reading carries), and it cannot be spoofed: nobody can deploy code at `0x...0809`. Once native reads are present the
reader uses them exclusively (no silent fallback to the relay on a failing native read). `Mode.RelayOnly` pins the
relay (for example until the native implementation has been reviewed); `Mode.NativeOnly` is for chains without a
relay. `test_switchesToNativeWithZeroCodeChange` demonstrates the switch.

What changes for a consumer at the switch: `observedAt` goes from "read on HyperEVM, one transit ago" to "this block",
so age checks become trivially satisfied. `szDecimals` should still be pinned or read separately (the relay does not
carry `perpAssetInfo`).

## Quick start

```bash
./script/install-deps.sh          # forge-std v1.17.0 into lib/ (git-ignored), no submodules
forge build
forge test                        # unit tests, conformance suite against mocks, golden vectors

# conformance against a live chain (HyperEVM passes; Elysium today skips: no precompiles)
forge test --fork-url https://rpc.hyperliquid.xyz/evm --match-path 'test/conformance/*' -vv

# the beacon against the real Elysium Inbox on a local fork of HyperEVM (nothing is broadcast)
HYPEREVM_RPC=https://rpc.hyperliquid.xyz/evm forge test --match-contract BeaconOnHyperEVMFork -vv

# reference pusher: unit tests, then a full local run on two anvil chains
forge build && cd script/pusher && npm ci && npm test && npm run e2e
```

## Verified facts and measurements

Checked against live chains with read-only calls while writing this repository (raw values in
[docs/CONFORMANCE.md](docs/CONFORMANCE.md) and `test/conformance/vectors/hyperevm-mainnet.json`):

- HyperEVM mainnet (chain id 999): precompile addresses, encodings and decimal conventions; for example `markPx(0)`
  raw `475530` with BTC `szDecimals = 5` is 47,553.0 (HyperEVM block 53,294,510, HyperCore block 1,249,311,458).
- The precompiles have no code (`eth_getCode` returns `0x`); an invalid index fails and consumes all gas forwarded to
  it; gas per read including the CALL overhead: 2,708 (`l1BlockNumber`), 3,766 (prices), 11,206 (`perpAssetInfo`).
- Past-block `eth_call`s to the precompiles return current HyperCore state on the public RPC.
- HyperCore advanced about 13 blocks per second over a 20-second sample.
- Elysium (chain id 99901): `0x...0809` is an empty account. Its Inbox on HyperEVM returns
  `calculateRetryableSubmissionFee(452, 1 gwei) = 4,112,000 gwei = (1400 + 6 * 452) * 1 gwei`.
- The ticket id computation in the pusher reproduces the hash of a real Elysium submit-retryable transaction.

## Sources

- Hyperliquid docs, HyperEVM, "Interacting with HyperCore" (read precompiles, decimals, failure behaviour, gas,
  CoreWriter): https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interacting-with-hypercore
- `L1Read.sol` and `CoreWriter.sol`, attached to that page (precompile addresses `0x800` to `0x814`, ABI types).
- Offchain Labs, nitro-contracts: `src/bridge/Inbox.sol`, `src/bridge/AbsInbox.sol`, `src/bridge/IInbox.sol`,
  `src/libraries/AddressAliasHelper.sol`: https://github.com/OffchainLabs/nitro-contracts
- Offchain Labs, nitro: `arbos/tx_processor.go` (submission, escrow, refunds, auto-redeem):
  https://github.com/OffchainLabs/nitro
- Arbitrum docs, parent-to-child messaging and retryable tickets:
  https://docs.arbitrum.io/how-arbitrum-works/deep-dives/l1-to-l2-messaging
- Arbitrum SDK, `ParentToChildMessage.calculateSubmitRetryableId` (ticket id construction):
  https://github.com/OffchainLabs/arbitrum-sdk

## License

MIT, see [LICENSE](LICENSE).
