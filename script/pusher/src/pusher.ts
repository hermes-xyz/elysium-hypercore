// Reference pusher: HyperCoreBeacon.push on the parent chain (HyperEVM) -> retryable ticket -> HyperCoreRelay on the
// child chain (Elysium). See docs/OPERATING.md for the reasoning behind every step.
//
//   npm run once      one push (or DRY_RUN=1 to only print what it would send)
//   npm start         the loop: interval and/or drift-triggered pushes, arrival tracking, runway monitoring
//
// Configuration: environment variables, see .env.example. Nothing here is tuned for a particular deployment: every
// number is a parameter.
import {
  createPublicClient,
  createWalletClient,
  decodeEventLog,
  defineChain,
  encodeFunctionData,
  formatEther,
  formatGwei,
  getAddress,
  http,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { ARB_RETRYABLE_TX, arbRetryableTxAbi, beaconAbi, inboxAbi, relayAbi } from "./abi.ts";
import { driftBps, pushParams, runwayHours } from "./fees.ts";
import { applyL1ToL2Alias, submitRetryableId } from "./retryable.ts";
import { NonceSender, short, sleep } from "./sender.ts";

// --- configuration ---------------------------------------------------------------------------------------------------

const env = (k: string, d?: string): string => {
  const v = process.env[k];
  if (v !== undefined && v !== "") return v;
  if (d !== undefined) return d;
  throw new Error(`missing ${k} (see .env.example)`);
};
const num = (k: string, d: string): number => {
  const v = Number(env(k, d));
  if (!Number.isFinite(v) || v < 0) throw new Error(`${k} must be a non-negative number`);
  return v;
};

const cfg = {
  parentRpc: env("PARENT_RPC"),
  childRpc: env("CHILD_RPC"),
  beacon: getAddress(env("BEACON")),
  relay: getAddress(env("RELAY")),
  mode: env("MODE", "both") as "interval" | "drift" | "both",
  intervalMs: num("INTERVAL_S", "30") * 1000,
  driftBps: BigInt(num("DRIFT_BPS", "50")),
  minGapMs: num("MIN_GAP_S", "5") * 1000,
  driftCheckMs: num("DRIFT_CHECK_S", "3") * 1000,
  childFeeMultiplier: BigInt(num("CHILD_FEE_MULTIPLIER", "3")),
  submissionFeeMultiplier: BigInt(num("SUBMISSION_FEE_MULTIPLIER", "3")),
  gasLimitMarginBps: BigInt(num("GAS_LIMIT_MARGIN_BPS", "0")),
  arrivalTimeoutMs: num("ARRIVAL_TIMEOUT_S", "120") * 1000,
  runwayAlertHours: num("RUNWAY_ALERT_HOURS", "48"),
  childRefundNotice: BigInt(env("CHILD_REFUND_NOTICE_WEI", "1000000000000000000")),
  webhook: env("ALERT_WEBHOOK_URL", ""),
  dryRun: env("DRY_RUN", "0") === "1",
  once: process.argv.includes("--once"),
};
if (!["interval", "drift", "both"].includes(cfg.mode)) throw new Error("MODE must be interval, drift or both");

// --- logging and alerts --------------------------------------------------------------------------------------------

const log = (m: string) => console.log(`${new Date().toISOString()} ${m}`);
const raised = new Map<string, number>();
async function alert(key: string, m: string) {
  const last = raised.get(key) ?? 0;
  if (Date.now() - last < 5 * 60_000) return; // repeat at most every 5 minutes while it lasts
  raised.set(key, Date.now());
  log(`ALERT ${key}: ${m}`);
  if (cfg.webhook) {
    await fetch(cfg.webhook, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ text: `pusher ${key}: ${m}` }) }).catch(
      (e) => log(`alert webhook failed: ${short(e)}`),
    );
  }
}
function clear(key: string) {
  if (raised.delete(key)) log(`alert cleared: ${key}`);
}

// --- clients ---------------------------------------------------------------------------------------------------------

async function chainOf(rpc: string, name: string) {
  const probe = createPublicClient({ transport: http(rpc) });
  const id = await probe.getChainId();
  return defineChain({ id, name, nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
}

type State = {
  lastPushMs: number;
  inFlight: boolean;
  pending: Map<bigint, { messageNum: bigint; ticketId: Hex; sentMs: number; readAt: bigint; txHash: Hex }>;
  costs: { at: number; wei: bigint }[]; // parent-chain spend per push (gas + value net of the beacon's refund)
  lastDriftCheckMs: number;
};

async function main() {
  const parentChain = await chainOf(cfg.parentRpc, "parent");
  const childChain = await chainOf(cfg.childRpc, "child");
  const parent = createPublicClient({ chain: parentChain, transport: http(cfg.parentRpc) }) as PublicClient;
  const child = createPublicClient({ chain: childChain, transport: http(cfg.childRpc) }) as PublicClient;
  const account = privateKeyToAccount(env("PUSHER_PRIVATE_KEY") as Hex);
  const wallet = createWalletClient({ account, chain: parentChain, transport: http(cfg.parentRpc) });
  const sender = new NonceSender(parent, wallet, account, parentChain, log);

  // Read the beacon's configuration once and check it against the relay.
  const rd = <T>(fn: string, args: unknown[] = []) =>
    parent.readContract({ address: cfg.beacon, abi: beaconAbi, functionName: fn as never, args: args as never }) as Promise<T>;
  const [feeds, minGasLimit, minMaxFeePerGas, msgLen, inbox, beaconRelay, listed, permissionless, pushFee] = await Promise.all([
    rd<readonly bigint[]>("feeds"),
    rd<bigint>("minGasLimit"),
    rd<bigint>("minMaxFeePerGas"),
    rd<bigint>("messageLength"),
    rd<Address>("inbox"),
    rd<Address>("relay"),
    rd<boolean>("isPusher", [account.address]),
    rd<boolean>("permissionless"),
    rd<bigint>("pushFee"),
  ]);
  if (getAddress(beaconRelay) !== cfg.relay) throw new Error(`the beacon points at relay ${beaconRelay}, not RELAY ${cfg.relay}`);
  const relayBeacon = (await child.readContract({ address: cfg.relay, abi: relayAbi, functionName: "beacon" })) as Address;
  if (getAddress(relayBeacon) !== cfg.beacon) throw new Error(`the relay accepts beacon ${relayBeacon}, not BEACON ${cfg.beacon}`);
  if (!listed && !permissionless) throw new Error(`${account.address} is not an allowed pusher of the beacon`);
  const fee = listed ? 0n : pushFee;
  log(
    `pusher ${account.address}: beacon ${cfg.beacon} (parent chain ${parentChain.id}) -> relay ${cfg.relay} (child chain ${childChain.id}); ` +
      `${feeds.length} feeds, floor ${minGasLimit} gas at >= ${formatGwei(minMaxFeePerGas)} gwei; mode ${cfg.mode}${cfg.dryRun ? " (DRY RUN)" : ""}`,
  );

  const st: State = { lastPushMs: 0, inFlight: false, pending: new Map(), costs: [], lastDriftCheckMs: 0 };

  /** Feeds whose live value (read through the beacon, i.e. the precompiles) moved DRIFT_BPS from the relayed one. */
  async function drifted(): Promise<string[]> {
    const [, values] = await rd<readonly [readonly bigint[], readonly bigint[], bigint]>("read");
    const relayed = await Promise.all(
      feeds.map((f) => child.readContract({ address: cfg.relay, abi: relayAbi, functionName: "latest", args: [f] }) as Promise<{ value: bigint }>),
    );
    const out: string[] = [];
    feeds.forEach((f, i) => {
      const d = driftBps(values[i] ?? 0n, relayed[i]?.value ?? 0n);
      if (d >= cfg.driftBps) out.push(`feed 0x${f.toString(16)} moved ${d} bps`);
    });
    return out;
  }

  async function due(): Promise<string | undefined> {
    const since = Date.now() - st.lastPushMs;
    if (st.inFlight || since < cfg.minGapMs) return;
    if (cfg.mode !== "drift" && since >= cfg.intervalMs) return "interval";
    if (cfg.mode !== "interval" && Date.now() - st.lastDriftCheckMs >= cfg.driftCheckMs) {
      st.lastDriftCheckMs = Date.now();
      const moved = await drifted();
      if (moved.length) return moved.join(", ");
    }
    if (cfg.mode === "drift" && st.lastPushMs === 0) return "first push";
    return;
  }

  async function push(reason: string) {
    const [pBlock, cBlock] = await Promise.all([parent.getBlock({ blockTag: "latest" }), child.getBlock({ blockTag: "latest" })]);
    const parentBase = pBlock.baseFeePerGas ?? 0n;
    const childBase = cBlock.baseFeePerGas ?? 0n;
    // eth_call evaluates block.basefee as 0 on many nodes: pass the base fee explicitly, inflated for safety.
    const submissionFee = (await parent.readContract({
      address: inbox,
      abi: inboxAbi,
      functionName: "calculateRetryableSubmissionFee",
      args: [msgLen, parentBase * cfg.submissionFeeMultiplier],
    })) as bigint;
    const p = pushParams({
      minGasLimit, minMaxFeePerGas, childBaseFee: childBase, childFeeMultiplier: cfg.childFeeMultiplier,
      gasLimitMarginBps: cfg.gasLimitMarginBps, submissionFee, pushFee: fee,
    });
    const data = encodeFunctionData({ abi: beaconAbi, functionName: "push", args: [p.gasLimit, p.maxFeePerGas, account.address] });
    log(
      `push (${reason}): child gasLimit ${p.gasLimit} at ${formatGwei(p.maxFeePerGas)} gwei (child base ${formatGwei(childBase)} gwei), ` +
        `submission <= ${formatEther(submissionFee)}, value ${formatEther(p.value)} (parent base ${formatGwei(parentBase)} gwei)`,
    );
    if (cfg.dryRun) {
      st.lastPushMs = Date.now();
      return;
    }
    const gas = await parent.estimateGas({ account, to: cfg.beacon, data, value: p.value }).catch((e) => {
      throw new Error(`estimateGas failed (the push would revert?): ${short(e)}`);
    });
    const priority = await parent.estimateMaxPriorityFeePerGas().catch(() => 0n);
    st.inFlight = true;
    st.lastPushMs = Date.now();
    try {
      const r = await sender.send({
        to: cfg.beacon, data, value: p.value, gas: (gas * 12n) / 10n,
        maxFeePerGas: parentBase * 2n + priority, maxPriorityFeePerGas: priority,
      });
      if (r.status !== "mined") {
        await alert("send", `push ${r.hash} ${r.status}: ${r.reason}`);
        st.lastPushMs = 0; // try again at the next tick
        return;
      }
      clear("send");
      const rc = r.receipt;
      if (rc.status !== "success") {
        await alert("revert", `push ${r.hash} reverted on the parent chain`);
        return;
      }
      clear("revert");
      // What the push really cost on the parent chain: its gas plus the deposit (the beacon returned the excess).
      const included = await parent.getBlock({ blockNumber: rc.blockNumber });
      for (const l of rc.logs) {
        if (getAddress(l.address) !== cfg.beacon) continue;
        const ev = (() => { try { return decodeEventLog({ abi: beaconAbi, data: l.data, topics: l.topics }); } catch { return undefined; } })();
        if (!ev || ev.eventName !== "Pushed") continue;
        const a = ev.args;
        const deposit = a.submissionCost + p.gasLimit * p.maxFeePerGas;
        st.costs.push({ at: Date.now(), wei: rc.gasUsed * rc.effectiveGasPrice + deposit + fee });
        const ticketId = submitRetryableId({
          childChainId: BigInt(childChain.id), messageNumber: a.messageNum, from: applyL1ToL2Alias(cfg.beacon),
          parentBaseFee: included.baseFeePerGas ?? 0n, deposit, maxFeePerGas: p.maxFeePerGas, gasLimit: p.gasLimit,
          to: cfg.relay, childCallValue: 0n, callValueRefundAddress: account.address, maxSubmissionFee: a.submissionCost,
          excessFeeRefundAddress: account.address,
          data: encodeFunctionData({ abi: relayUpdateAbi, functionName: "update", args: [a.feeds, a.values, a.l1Block, a.readAt] }),
        });
        st.pending.set(a.l1Block, { messageNum: a.messageNum, ticketId, sentMs: Date.now(), readAt: a.readAt, txHash: r.hash });
        log(`pushed in ${r.hash}: HyperCore block ${a.l1Block}, message ${a.messageNum}, ticket ${ticketId}`);
      }
    } finally {
      st.inFlight = false;
    }
  }

  /** A reading has landed when the relay's newest message is at or past its HyperCore block. */
  async function checkArrivals() {
    if (st.pending.size === 0) return;
    const [l1, readAt, arrivedAt] = (await child.readContract({ address: cfg.relay, abi: relayAbi, functionName: "latestMessage" })) as readonly [bigint, bigint, bigint];
    for (const [block, t] of st.pending) {
      if (l1 >= block) {
        if (l1 === block) log(`landed: HyperCore block ${block}, transit ${arrivedAt - readAt} s`);
        st.pending.delete(block);
        clear(`ticket:${block}`);
        continue;
      }
      if (Date.now() - t.sentMs > cfg.arrivalTimeoutMs) {
        const timeout = await child
          .readContract({ address: ARB_RETRYABLE_TX, abi: arbRetryableTxAbi, functionName: "getTimeout", args: [t.ticketId] })
          .then((x) => `redeemable until ${new Date(Number(x) * 1000).toISOString()}`, () => "not redeemable (redeemed, expired or not created yet)");
        await alert(
          `ticket:${block}`,
          `reading of HyperCore block ${block} (parent tx ${t.txHash}, ticket ${t.ticketId}) not on the child chain after ` +
            `${Math.round((Date.now() - t.sentMs) / 1000)} s; ticket ${timeout}. Check the child base fee against the ticket's maxFeePerGas.`,
        );
      }
      if (Date.now() - t.sentMs > 3_600_000) st.pending.delete(block);
    }
  }

  /** Parent-chain runway at the observed burn; child-chain refunds that wait to be swept. */
  async function checkBalances() {
    const [pBal, cBal] = await Promise.all([
      parent.getBalance({ address: account.address }),
      child.getBalance({ address: account.address }),
    ]);
    const hour = Date.now() - 3_600_000;
    st.costs = st.costs.filter((c) => c.at >= hour);
    if (st.costs.length) {
      const avg = st.costs.reduce((s, c) => s + c.wei, 0n) / BigInt(st.costs.length);
      const hours = runwayHours(pBal, avg, st.costs.length);
      if (hours < cfg.runwayAlertHours) await alert("runway", `parent balance ${formatEther(pBal)} lasts ~${hours.toFixed(1)} h at ${st.costs.length} pushes/h`);
      else clear("runway");
    }
    if (cBal >= cfg.childRefundNotice) log(`child-chain refunds: ${formatEther(cBal)} on ${account.address}: sweep or bridge them back (docs/OPERATING.md)`);
  }

  let lastBalanceCheck = 0;
  for (;;) {
    try {
      const why = cfg.once ? "once" : await due();
      if (why) await push(why);
      await checkArrivals();
      if (Date.now() - lastBalanceCheck > 60_000) {
        lastBalanceCheck = Date.now();
        await checkBalances();
      }
    } catch (e) {
      await alert("loop", short(e));
    }
    if (cfg.once) {
      // wait for the arrival of the one push, then exit
      const until = Date.now() + cfg.arrivalTimeoutMs;
      while (st.pending.size && Date.now() < until) {
        await sleep(2_000);
        await checkArrivals().catch((e) => log(short(e)));
      }
      process.exit(st.pending.size ? 1 : 0);
    }
    await sleep(1_000);
  }
}

const relayUpdateAbi = [
  {
    type: "function",
    name: "update",
    stateMutability: "nonpayable",
    inputs: [
      { name: "feeds", type: "uint64[]" },
      { name: "values", type: "uint64[]" },
      { name: "l1Block", type: "uint64" },
      { name: "readAt", type: "uint64" },
    ],
    outputs: [],
  },
] as const;

main().catch((e) => {
  console.error(short(e));
  process.exit(1);
});
