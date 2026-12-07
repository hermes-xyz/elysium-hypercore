# Cost anatomy of the relay

What one push costs, where each unit of gas goes, how to reduce it, and why native reads remove it. All gas figures
are measured by this repository's tests (`test/unit/HyperCoreRelay.t.sol` `test_gas_updateRegimes`,
`test/unit/EndToEnd.t.sol`, `test/fork/BeaconOnHyperEVMFork.t.sol`); all fee levels are illustrative and should be
replaced with current values.

## 1. The three bills of a push

```
                     HyperEVM (parent)                              Elysium (child)
push tx  ─────────►  intrinsic + calldata                          
                     beacon: n precompile reads + encoding          
                     Inbox + Bridge: delayed message                
                     ─────────────── parentGasUsed × parentGasPrice  (paid, final)
deposit  ─────────►  submission fee + gasLimit × maxFeePerGas  ───► minted to alias(beacon), then:
                                                                     gasUsed × childBaseFee      (paid, final)
                                                                     everything else             (refunded to refundTo)
```

```
parentCost  = parentGasUsed × parentGasPrice
childCost   = childGasUsed  × childBaseFee
submission  = (1400 + 6 × L) × parentBaseFee            L = calldata length of relay.update = 196 + 64 n bytes
deposit     = submission + gasLimit × maxFeePerGas       (the beacon forwards exactly this)
refund      = deposit − childCost                        (on Elysium, to refundTo, after a successful auto-redeem)
trueCost    = parentCost + childCost
```

The submission fee is charged at submission and refunded when the redeem succeeds (Nitro
`arbos/tx_processor.go`: the retry transaction carries the submission fee as `SubmissionFeeRefund` and refunds it on
success). The difference `(maxFeePerGas − childBaseFee) × gasLimit` is refunded at submission, the unused gas
`(gasLimit − gasUsed) × childBaseFee` after the redeem. So `maxFeePerGas` and `gasLimit` decide the **escrow**, not
the cost.

## 2. Parent side

Measured against the real Elysium Inbox on a local fork of HyperEVM, 6 feeds: **142,342** gas of execution for
`push()` (beacon reads and encoding, `calculateRetryableSubmissionFee`, `createRetryableTicket`, the Bridge's
delayed-message accumulator and its events, the excess refund), plus the 21,000 intrinsic and about 600 of calldata.
The Inbox and Bridge part is roughly fixed per message; the beacon part grows with `n` by one precompile read
(3,766 gas including CALL overhead, measured on HyperEVM) and the encoding of two words.

## 3. Child side: where the gas goes

`relay.update` writes, per stored feed, one ring slot (the 32-byte reading) and one counter slot, reads the previous
reading for the ordering check, and emits one event. EIP-2929 / EIP-2200 / EIP-3529 prices:

| Operation | Gas |
|---|---|
| SSTORE zero → non-zero, cold slot | 22,100 (20,000 + 2,100) |
| SSTORE non-zero → non-zero, cold slot | 5,000 (2,900 + 2,100) |
| SLOAD, cold | 2,100 |
| LOG with 2 topics and 128 bytes of data | 375 + 2 × 375 + 8 × 128 = 2,149 |
| calldata byte, zero / non-zero | 4 / 16 |

This gives three regimes per feed:

| Regime | When | Ring slot | Counter | Measured per feed | Measured base |
|---|---|---|---|---|---|
| **first** | the feed's first reading | 22,100 | 22,100 | ~48,200 | ~24,400 |
| **filling** | the ring is not full yet | 22,100 | 5,000 | ~33,700 | ~7,300 |
| **wrapped** | the ring has wrapped: every write reuses a slot | 5,000 | 5,000 | ~16,600 | ~7,300 |

Execution gas of `update` (cold slots, as in a fresh transaction):

| feeds | first | filling | wrapped |
|---|---|---|---|
| 1 | 72,543 | 40,977 | 23,877 |
| 6 | 313,395 | 209,499 | 106,899 |
| 32 | 1,565,849 | 1,086,003 | 538,965 |

The child total adds 21,000 intrinsic and the calldata: for 6 feeds 338,550 / 232,160 / 129,885 in the three regimes;
for 32 feeds 1,595,006 in the first regime.

**Why a ring.** An append-only history writes a fresh slot (22,100) per feed per push forever. A ring of `capacity`
readings pays that only for the first `capacity` pushes and 5,000 afterwards: the steady state is about half the
cost. The trade-off is that history older than `capacity` readings is gone (`firstAfter` reports whether its answer
is still provable). With a permissionless beacon, `minInterval` guarantees the ring covers at least
`capacity × minInterval` seconds.

### Sizing the gas floor

The floor must cover the **worst** delivery, not the typical one, because a redeem that runs out of gas leaves a
ticket that someone can land later at a time of their choosing. The worst case is the first regime (every slot new)
for the maximum number of feeds, including intrinsic and calldata gas:

```
worst(n) ≈ 21,000 + calldata(n) + 24,400 + 48,200 × n
floor(n) = gasBase + gasPerFeed × n     with a margin above worst(n) for every n in 1..MAX_FEEDS
```

The example values used in the tests, `gasBase = 60,000` and `gasPerFeed = 65,000`, give 450,000 for 6 feeds and
2,140,000 for 32 (measured worst case 1,595,006: 34% margin). `test_floorCoversWorstCase_32feeds` fails if a change to
the relay breaks that. Re-measure after any change to the relay or to the chain's gas schedule.

## 4. A worked example

Illustrative levels: parent base fee 0.1 gwei, child base fee 0.5 gwei, 6 feeds in the wrapped regime,
`gasLimit = 450,000`, `maxFeePerGas = 3 × 0.5 = 1.5 gwei`:

| Item | Formula | HYPE |
|---|---|---|
| parent cost | ~164,000 × 0.1 gwei | 0.0000164 |
| child cost | 129,885 × 0.5 gwei | 0.0000649 |
| **true cost per push** | | **0.0000813** |
| submission fee (refunded on success) | (1400 + 6 × 580) × 0.1 gwei | 0.000000488 |
| gas escrow | 450,000 × 1.5 gwei | 0.000675 |
| deposit sent from HyperEVM | | 0.000675 |
| refunded on Elysium | deposit − child cost | 0.000611 |

Per day, as a function of the push interval (same assumptions):

| interval | pushes/day | true cost/day | HYPE moved to Elysium as refunds/day |
|---|---|---|---|
| 10 s | 8,640 | 0.70 | 5.3 |
| 30 s | 2,880 | 0.23 | 1.8 |
| 120 s | 720 | 0.059 | 0.44 |
| 600 s | 144 | 0.012 | 0.088 |

The second column of money is the operational trap: the pusher pays the escrow on HyperEVM and receives it back on
Elysium, so its HyperEVM balance drains about eight times faster than the true cost would suggest unless the refunds
are brought back (docs/OPERATING.md, section 2).

## 5. How to cut the cost

Ordered roughly by gain:

1. **Pack readings.** All feeds of one push share `l1Block`, `readAt` and `arrivedAt`. Store one header slot per
   message and the values four `uint64` to a slot: `1 + ceil(n / 4)` slot writes per push instead of `2n`. For 6
   feeds in the wrapped regime that is 3 × 5,000 instead of 12 × 5,000 of storage. The cost: per-feed ordering
   becomes per-message ordering (feeds are always read together anyway), and per-feed history needs the feed's
   position in the message.
2. **Drop the per-feed counter.** One message counter instead of one counter per feed saves a 5,000 write per feed
   (the reference relay keeps per-feed counters so that each feed's history is independent).
3. **Drop per-feed events.** The data is already public in the parent-chain calldata and in storage; one event per
   message instead of one per feed saves about 2,000 gas per feed.
4. **Push only what moved.** A drift-triggered pusher (docs/OPERATING.md, section 5) can push a subset: the beacon
   then needs a `push(mask)` variant, and the child cost scales with the number of feeds sent. The parent cost and
   the intrinsic gas are fixed per push, so very small pushes are relatively expensive.
5. **Batch.** Fewer pushes with more feeds amortise the fixed parts (21,000 child intrinsic, ~7,300 base, the
   parent's Inbox and Bridge work).
6. **Choose the interval from the consumers' needs.** The cost is linear in the push rate; a consumer that accepts
   readings up to `A` seconds old needs a push at least every `A − transit` seconds, and drift triggers cover fast
   markets without paying for idle ones.
7. **Do not lower `maxFeePerGas` to save money.** It does not change the true cost (the excess is refunded); it only
   lowers the escrow, at the price of failed auto-redeems when the child base fee rises.

## 6. Native reads remove the line item

With native precompiles on Elysium (docs/SPEC.md):

- no push, no ticket, no escrow, no refunds to sweep, no pusher to operate or fund;
- an application pays only the gas of its own reads, about 3,766 gas for a price including CALL overhead on HyperEVM's
  schedule, at the moment it needs the value;
- the cost does not depend on how many feeds exist or how often prices move;
- freshness is per block instead of one transit.

Even under Option A of the specification (snapshots delivered through the delayed inbox by a system contract), the
chain pays for one snapshot stream for all applications, instead of each application or relay paying for its own.
