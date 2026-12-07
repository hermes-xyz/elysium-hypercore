# Operating the relay

How to deploy and run the reference relay (`HyperCoreBeacon` on HyperEVM, `HyperCoreRelay` on Elysium) and the
reference pusher (`script/pusher`), and the operational lessons that are not visible in the contracts. Every number
below is a parameter with a neutral example value; pick yours from your consumers' requirements and current fees.

## Contents

1. [Deployment](#1-deployment)
2. [Refunds land on the child chain](#2-refunds-land-on-the-child-chain)
3. [Node quirks: track by nonce, not by the RPC's answer](#3-node-quirks-track-by-nonce-not-by-the-rpcs-answer)
4. [Fees and gas parameters](#4-fees-and-gas-parameters)
5. [When to push: fixed interval, drift, or both](#5-when-to-push-fixed-interval-drift-or-both)
6. [Monitoring and alerting](#6-monitoring-and-alerting)
7. [Stuck tickets](#7-stuck-tickets)
8. [Storage sizing](#8-storage-sizing)
9. [Keys and access](#9-keys-and-access)
10. [The reference pusher](#10-the-reference-pusher)

## 1. Deployment

The beacon needs the relay's address (the ticket's `to`) and the relay needs the beacon's (to derive the alias it
accepts). Break the cycle in one of two ways:

- deploy the beacon with a placeholder relay, deploy the relay with the beacon's address, then call
  `beacon.setRelay(relay)` (what `test/unit/EndToEnd.t.sol` and `script/pusher/src/e2e-anvil.ts` do); or
- predict the relay's address from the Elysium deployer's address and nonce and deploy the beacon first.

Parameters:

| Contract | Parameter | Example | Notes |
|---|---|---|---|
| Beacon | `inbox` | Elysium's Inbox on HyperEVM | read it from Kinetiq's published deployment; at the time of writing `0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff` answered as Elysium's Inbox (its Bridge is `0x503D572157113fAaaD4DbeD2647Bb10b949216B6`) |
| Beacon | `feeds` | `Feeds.mark(0)`, `Feeds.oracle(0)`, `Feeds.spot(107)` | at most 32; the order is the message order |
| Beacon | `gasBase`, `gasPerFeed` | 60,000 / 65,000 | from the measured worst case plus a margin ([COSTS](COSTS.md#sizing-the-gas-floor)) |
| Beacon | `minMaxFeePerGas` | a few times Elysium's usual base fee | a floor, not a target |
| Beacon | `permissionless`, `pushFee`, `minInterval` | `false`, 0, 0 | see section 9 |
| Relay | `capacity` | 64 | readings per feed; history depth = capacity × push interval |
| Relay | `maxDelay` | 0 (off) | skip readings that arrive more than this many seconds after they were read |
| Relay | `maxFutureDrift` | 30 | tolerated clock skew between the chains |

`maxDelay` trades completeness for timeliness: with it, a ticket that sat unredeemed and is landed by hand later is
skipped instead of becoming the latest reading. Without it, such a reading is stored only if it is still newer than
everything stored (the relay never accepts an older HyperCore block), and consumers' age checks reject it. If you set
it, set it well above the normal transit, or ordinary pushes will be skipped during a slow period.

Before pointing consumers at a relay, run the pusher once with `DRY_RUN=1`, then once for real (`npm run once`), and
check `relay.latest(feed)` and `arrivedAt − readAt`.

## 2. Refunds land on the child chain

Every push deposits `submission + gasLimit × maxFeePerGas` on HyperEVM. On Elysium, ArbOS refunds everything the
redeem did not use to `excessFeeRefundAddress`, which the beacon sets to the pusher's address (or `refundTo`). The
result ([COSTS](COSTS.md#4-a-worked-example)): the pusher's HyperEVM balance falls by the escrow on every push, while
its Elysium balance rises by almost the same amount. A pusher that only watches its HyperEVM balance sees a burn
several times the true cost and runs dry early.

Ways to handle it:

- **Bring it back.** Periodically bridge the Elysium balance back to HyperEVM. Elysium's canonical withdrawal path is
  optimistic (it finalises after the chain's challenge period), so a canonical sweep is slow; a liquidity bridge is
  fast but adds its own trust and fees. Either way, keep enough on HyperEVM to cover the escrow of all pushes until the
  sweep arrives.
- **Use it where it lands.** If you also run keys on Elysium (keepers, other services), fund them from the refunds
  instead of bridging.
- **Send it elsewhere.** `push(gasLimit, maxFeePerGas, refundTo)` lets you direct refunds to a treasury address on
  Elysium. A refund address that is a contract on HyperEVM is aliased by the Inbox: its funds arrive at the alias on
  Elysium, which only that HyperEVM contract can move (through its own retryables). Use an EOA or a contract that
  exists on Elysium.
- **Shrink the escrow.** A lower `maxFeePerGas` multiplier or a tighter `gasLimit` reduces what is in flight, but not
  below what keeps auto-redeems reliable (section 4).

Runway is the parent-chain balance divided by the **escrow rate**, not by the cost rate, until the refunds come back.
The reference pusher measures the actual spend per push and alerts when the runway falls under `RUNWAY_ALERT_HOURS`;
it logs a reminder when the Elysium balance passes `CHILD_REFUND_NOTICE_WEI`.

## 3. Node quirks: track by nonce, not by the RPC's answer

Observed on HyperEVM's public RPC and common elsewhere:

- **A send can report an error and still be mined.** `eth_sendRawTransaction` may time out or return an error after
  the transaction has been accepted. A sender that retries with a new nonce then sends twice; one that drops the push
  loses track of a ticket that will land.
- **Load-balanced RPCs disagree on the head.** Consecutive requests can be served by nodes at different heights; a
  request for `latest` can even fail with "invalid block height". Never infer "not mined" from one failed lookup.
- **`block.basefee` is 0 in `eth_call` on many nodes.** A fee quote computed by a view function from `block.basefee`
  returns zero submission cost. Pass the base fee explicitly (the beacon's `quote(..., parentBaseFee, ...)`, the
  Inbox's `calculateRetryableSubmissionFee(len, baseFee)`), inflated for the blocks until inclusion; the beacon
  recomputes the exact fee on chain and returns the excess.
- **HyperEVM has two block kinds.** Small, frequent blocks with a low gas limit and large, infrequent ones. A push
  fits small blocks; an account configured to use large blocks has its transactions wait for the next large block.

What the reference sender (`script/pusher/src/sender.ts`) does:

```
nonce  = local counter, initialised from getTransactionCount(pending)
signed = sign(tx with nonce)            hash = keccak256(signed)      known before broadcasting
try sendRawTransaction(signed)          on error: do NOT re-sign, keep tracking
loop until timeout:
    receipt(hash) exists                 -> mined
    getTransactionCount(latest) > nonce  -> the nonce is used: wait briefly for the receipt, else "unknown"
timeout: neither                        -> "dropped": resync the nonce from the node before the next send
```

A transaction reported "dropped" may still be in some node's mempool and be mined later; the next transaction then
fails with a nonce error and the sender resynchronises. For pushes this is harmless (the relay ignores readings that
are not newer), which is one more reason for the relay's never-revert, skip-if-stale design.

## 4. Fees and gas parameters

| Parameter | Rule | Too low | Too high |
|---|---|---|---|
| `gasLimit` | at least the beacon's `minGasLimit()` | the redeem runs out of gas; the ticket stays redeemable | larger escrow (refunded) |
| `maxFeePerGas` | `max(beacon floor, childBaseFee × k)` | no auto-redeem if the base fee rises above it before the message is processed | larger escrow (refunded) |
| submission estimate | `calculateRetryableSubmissionFee(len, parentBaseFee × m)` | the push reverts (`InsufficientValue`) if the parent base fee rises | none: the beacon forwards the exact fee and returns the rest |
| parent gas price | `parentBaseFee × 2 + priority` | the push waits | none beyond the usual |

`k` must cover the child base fee's rise during the transit (the auto-redeem is priced when the delayed message is
processed, not when it was sent). The reference pusher uses `CHILD_FEE_MULTIPLIER` and `SUBMISSION_FEE_MULTIPLIER`
(examples: 3 and 3).

## 5. When to push: fixed interval, drift, or both

| Policy | Behaviour | Cost | Worst-case staleness |
|---|---|---|---|
| Fixed interval `I` | push every `I` seconds | linear in `1 / I`, independent of the market | `I + transit` |
| Drift `D` | push when any feed moved `D` bps from its relayed value (checked every `C` s) | proportional to volatility; near zero in quiet markets | unbounded in time if nothing moves (price error bounded by `D`) |
| Both | interval as a heartbeat, drift for fast moves | heartbeat cost + volatile periods | `min(I, time to move D) + transit` |

Notes:

- The drift check in the reference pusher reads the live values **through the beacon** (`beacon.read()` as an
  `eth_call` on HyperEVM), so it compares like with like (the same precompiles, the same scaling) and needs no
  external price API.
- A minimum gap (`MIN_GAP_S`) bounds the push rate in a crash, when every check fires.
- Consumers should derive their maximum age from the policy: with a heartbeat `I` and a measured transit `T_p99`,
  accept readings up to about `I + T_p99 + margin`. With drift only, consumers must also accept that a quiet feed can
  be old and still correct, or use the heartbeat.
- With a permissionless beacon, anyone can add pushes; the beacon's `minInterval` bounds the rate and therefore how
  fast the ring's history turns over.

## 6. Monitoring and alerting

| Signal | Source | Alert when |
|---|---|---|
| Arrival | `relay.latestMessage().l1Block >= pushed l1Block` | not arrived within `ARRIVAL_TIMEOUT_S` |
| Ticket status | `ArbRetryableTx(0x6E).getTimeout(ticketId)` | still redeemable after the timeout: the auto-redeem did not happen |
| Transit | `arrivedAt − readAt` per reading | p99 above what consumers' max age assumes |
| Skips | relay `ReadingSkipped` / `MessageSkipped` events | any `Late` or `Future`; repeated `Stale` (out-of-order delivery) |
| Staleness | `block.timestamp − latest(feed).readAt` on Elysium | above the consumers' max age |
| Runway | parent balance / measured spend rate | under `RUNWAY_ALERT_HOURS` |
| Refunds | pusher balance on Elysium | above the sweep threshold |
| Fee floor | Elysium base fee vs the beacon's `minMaxFeePerGas` | base fee approaching the floor |
| Configuration | `beacon.relay()`, `relay.beacon()`, `beacon.isPusher(pusher)` | any mismatch (the pusher refuses to start on one) |
| Asset parameters | `perpAssetInfo(perp).szDecimals` on HyperEVM | changed from the value consumers pinned |

The reference pusher implements arrival, ticket status, runway and refunds, prints `ALERT ...` lines (repeated at
most every five minutes, with a matching `alert cleared`), and can POST them to `ALERT_WEBHOOK_URL`. It strips URLs
from error messages, since an RPC URL may embed an API key.

## 7. Stuck tickets

A ticket is stuck when its auto-redeem was not scheduled (fee cap under the base fee) or failed (out of gas). Anyone
can redeem it within a week through `ArbRetryableTx.redeem(ticketId)` on Elysium. Whether you should:

- if a newer reading has landed since, redeeming it stores nothing (`Stale`) but does consume it, so nobody else can
  land it later; with `maxDelay` set it would be skipped as `Late` anyway;
- if it is the newest reading and still fresh enough for your consumers, redeeming it lands it.

The ticket id is the hash of the child chain's submit-retryable transaction and can be computed from the push
(`script/pusher/src/retryable.ts`, the same construction as the Arbitrum SDK's `calculateSubmitRetryableId`; it was
checked against a real Elysium submit-retryable transaction):

```
ticketId = keccak256(0x69 ‖ rlp([childChainId, pad32(messageNum), alias(beacon), parentBaseFee, deposit,
                                 maxFeePerGas, gasLimit, relay, 0, refundTo, submission, refundTo, calldata]))
```

`parentBaseFee` is the base fee of the HyperEVM block that included the push; `messageNum` and `submission` are in the
beacon's `Pushed` event.

## 8. Storage sizing

- Each reading is one 32-byte slot: `uint64 value, uint64 l1Block, uint64 readAt, uint64 arrivedAt`.
- A relay with `F` feeds and capacity `C` uses at most `F × (C + 1)` slots plus one for the newest message.
- The first `C` pushes of a feed write fresh slots (22,100 gas each); afterwards slots are reused (5,000). Pick `C`
  from the history your consumers need (`firstAfter` lookups, disputes) divided by the push interval, not larger:
  a larger ring delays the cheaper steady state.
- To store more per slot, pack per message rather than per feed ([COSTS, section 5](COSTS.md#5-how-to-cut-the-cost)).

## 9. Keys and access

- Use a dedicated pusher key that holds only what the runway needs. Its only power is to spend its own balance and
  choose the timing of reads.
- Allow-list it (`setPusher`). Rotate by allow-listing the new key before removing the old one.
- The beacon owner can change feeds, floors, access and the relay address. Treat it as an admin key (multisig).
  It cannot alter values.
- Permissionless mode (`setAccess(true, fee, recipient, minInterval)`): anyone may push and pays the escrow and the
  fee; the beacon still enforces the floors. Set `minInterval` so that the ring covers the history consumers need.

## 10. The reference pusher

```
script/pusher/
  .env.example         every parameter, with neutral example values
  src/pusher.ts        the loop: decide, size, send, track arrival, monitor
  src/fees.ts          pure fee arithmetic (unit-tested in fees.test.ts)
  src/sender.ts        nonce- and hash-tracking sender (section 3)
  src/retryable.ts     alias and ticket id helpers
  src/abi.ts           minimal ABIs
  src/e2e-anvil.ts     full local run on two anvil chains with a simulated auto-redeemer
```

```bash
cd script/pusher
npm ci
npm test                      # fee arithmetic
cp .env.example .env          # fill in RPCs, BEACON, RELAY and the key (never commit .env)
DRY_RUN=1 npm run once        # print what it would send
npm run once                  # one push, waits for arrival on Elysium, exits 0 when it landed
npm start                     # the loop

# local end-to-end on two anvil chains (needs `forge build` at the repository root first)
npm run e2e
```

On start the pusher checks that `beacon.relay()` is `RELAY`, that `relay.beacon()` is `BEACON` and that its key may
push, and refuses to run otherwise. Each push logs the child gas limit, fee cap, child and parent base fees, the
submission estimate and the value, then the HyperCore block, message number and ticket id; each arrival logs the
transit.
