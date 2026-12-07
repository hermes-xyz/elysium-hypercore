// Local end-to-end run of the reference pusher on two anvil chains (nothing touches a real network):
//
//   parent anvil (plays HyperEVM): MockHyperCore at the precompile addresses, MockInbox, HyperCoreBeacon
//   child anvil  (plays Elysium):  HyperCoreRelay
//   a small "auto-redeemer" replays each ticket recorded by MockInbox on the child chain from the beacon's ALIASED
//   address, as ArbOS would (and skips tickets whose maxFeePerGas is under the child base fee)
//
// Then it runs `pusher.ts --once` twice (the second time after moving a price) and checks the relay.
//
//   (repo root) forge build && cd script/pusher && npm run e2e
import { spawn, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  defineChain,
  http,
  parseAbi,
  parseEther,
  type Abi,
  type Address,
  type Hex,
} from "viem";
import { mnemonicToAccount } from "viem/accounts";
import { applyL1ToL2Alias } from "./retryable.ts";
import { relayAbi } from "./abi.ts";

const here = dirname(fileURLToPath(import.meta.url));
const OUT = resolve(here, "../../../out");
const artifact = (file: string, name: string) => {
  const j = JSON.parse(readFileSync(resolve(OUT, file, `${name}.json`), "utf8"));
  return { abi: j.abi as Abi, bytecode: j.bytecode.object as Hex, deployed: j.deployedBytecode.object as Hex };
};

// anvil's public development mnemonic (not a secret): account 0 deploys, owns and pushes
const dev = mnemonicToAccount("test test test test test test test test test test test junk");
const PARENT = { port: 18545, id: 31337 };
const CHILD = { port: 18546, id: 99901 };

const chain = (id: number, port: number) =>
  defineChain({ id, name: `anvil-${id}`, nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 }, rpcUrls: { default: { http: [`http://127.0.0.1:${port}`] } } });

function startAnvil(port: number, chainId: number): ChildProcess {
  return spawn("anvil", ["--port", String(port), "--chain-id", String(chainId), "--silent"], { stdio: "ignore" });
}

async function waitRpc(url: string) {
  for (let i = 0; i < 50; i++) {
    try {
      await createPublicClient({ transport: http(url) }).getChainId();
      return;
    } catch {
      await new Promise((r) => setTimeout(r, 200));
    }
  }
  throw new Error(`anvil at ${url} did not start`);
}

function runPusher(env: Record<string, string>): Promise<number> {
  return new Promise((ok) => {
    const p = spawn("npx", ["tsx", resolve(here, "pusher.ts"), "--once"], { env: { ...process.env, ...env }, stdio: "inherit" });
    p.on("exit", (code) => ok(code ?? 1));
  });
}

async function main() {
  const anvils = [startAnvil(PARENT.port, PARENT.id), startAnvil(CHILD.port, CHILD.id)];
  const stop = () => anvils.forEach((a) => a.kill());
  process.on("exit", stop);
  try {
    const pc = chain(PARENT.id, PARENT.port);
    const cc = chain(CHILD.id, CHILD.port);
    const pUrl = pc.rpcUrls.default.http[0]!;
    const cUrl = cc.rpcUrls.default.http[0]!;
    await Promise.all([waitRpc(pUrl), waitRpc(cUrl)]);
    const parent = createPublicClient({ chain: pc, transport: http(pUrl) });
    const child = createPublicClient({ chain: cc, transport: http(cUrl) });
    const pw = createWalletClient({ account: dev, chain: pc, transport: http(pUrl) });
    const cw = createWalletClient({ account: dev, chain: cc, transport: http(cUrl) });
    const ptest = createTestClient({ mode: "anvil", chain: pc, transport: http(pUrl) });
    const ctest = createTestClient({ mode: "anvil", chain: cc, transport: http(cUrl) });

    const deploy = async (w: typeof pw, pub: typeof parent, a: ReturnType<typeof artifact>, args: unknown[]) => {
      const hash = await w.deployContract({ abi: a.abi, bytecode: a.bytecode, args } as never);
      const r = await pub.waitForTransactionReceipt({ hash });
      return r.contractAddress as Address;
    };
    const write = async (w: typeof pw, pub: typeof parent, address: Address, abi: Abi, functionName: string, args: unknown[]) => {
      const hash = await w.writeContract({ address, abi, functionName, args } as never);
      await pub.waitForTransactionReceipt({ hash });
    };

    // 1. mock precompiles on the parent chain
    const mock = artifact("MockHyperCore.sol", "MockHyperCore");
    const PC = { mark: "0x0000000000000000000000000000000000000806", spot: "0x0000000000000000000000000000000000000808", l1: "0x0000000000000000000000000000000000000809" } as const;
    for (const a of Object.values(PC)) await ptest.setCode({ address: a, bytecode: mock.deployed });
    await write(pw, parent, PC.l1, mock.abi, "setL1Base", [1_249_311_000n]);
    await write(pw, parent, PC.mark, mock.abi, "setValue", [0, 475_530n]);
    await write(pw, parent, PC.mark, mock.abi, "setValue", [1, 144_930n]);
    await write(pw, parent, PC.spot, mock.abi, "setValue", [107, 57_702_000n]);

    // 2. inbox + beacon (parent), relay (child), then point the beacon at the relay
    const inbox = await deploy(pw, parent, artifact("MockInbox.sol", "MockInbox"), []);
    const beaconArt = artifact("HyperCoreBeacon.sol", "HyperCoreBeacon");
    const feeds = [1n << 32n, (1n << 32n) | 1n, (3n << 32n) | 107n];
    const beacon = await deploy(pw, parent, beaconArt, [inbox, "0x0000000000000000000000000000000000000001", dev.address, feeds, 60_000n, 65_000n, 10_000_000n]);
    const relay = await deploy(cw, child, artifact("HyperCoreRelay.sol", "HyperCoreRelay"), [beacon, 64n, 0n, 30n]);
    await write(pw, parent, beacon, beaconArt.abi, "setRelay", [relay]);
    await write(pw, parent, beacon, beaconArt.abi, "setPusher", [dev.address, true]);
    console.log(`e2e: beacon ${beacon} (parent), relay ${relay} (child), sender alias ${applyL1ToL2Alias(beacon)}`);

    // 3. the auto-redeemer
    const inboxAbi = parseAbi([
      "function ticketCount() view returns (uint256)",
      "struct Ticket { address sender; address to; uint256 l2CallValue; uint256 maxSubmissionCost; address excessFeeRefundAddress; address callValueRefundAddress; uint256 gasLimit; uint256 maxFeePerGas; uint256 deposit; bytes data; }",
      "function ticket(uint256) view returns (Ticket)",
    ]);
    let seen = 0n;
    let stopRedeemer = false;
    const redeemer = (async () => {
      while (!stopRedeemer) {
        const n = (await parent.readContract({ address: inbox, abi: inboxAbi, functionName: "ticketCount" })) as bigint;
        for (; seen < n; seen++) {
          const t = (await parent.readContract({ address: inbox, abi: inboxAbi, functionName: "ticket", args: [seen] })) as {
            sender: Address; to: Address; gasLimit: bigint; maxFeePerGas: bigint; data: Hex;
          };
          const base = (await child.getBlock()).baseFeePerGas ?? 0n;
          if (t.maxFeePerGas < base) {
            console.log(`e2e: ticket ${seen} NOT auto-redeemed (maxFeePerGas ${t.maxFeePerGas} < child base fee ${base})`);
            continue;
          }
          const from = applyL1ToL2Alias(t.sender);
          await ctest.impersonateAccount({ address: from });
          await ctest.setBalance({ address: from, value: parseEther("1") });
          const hash = await createWalletClient({ chain: cc, transport: http(cUrl) }).sendTransaction({
            account: from, to: t.to, data: t.data, gas: t.gasLimit, maxFeePerGas: t.maxFeePerGas, chain: cc,
          } as never);
          const r = await child.waitForTransactionReceipt({ hash });
          console.log(`e2e: ticket ${seen} redeemed on the child chain: ${r.status}, gas used ${r.gasUsed} of ${t.gasLimit}`);
        }
        await new Promise((r) => setTimeout(r, 300));
      }
    })();

    // 4. the pusher, twice
    const env = {
      PARENT_RPC: pUrl, CHILD_RPC: cUrl, BEACON: beacon, RELAY: relay,
      PUSHER_PRIVATE_KEY: `0x${Buffer.from(dev.getHdKey().privateKey!).toString("hex")}`,
      ARRIVAL_TIMEOUT_S: "20",
    };
    if ((await runPusher(env)) !== 0) throw new Error("first push did not land");
    await write(pw, parent, PC.mark, mock.abi, "setValue", [0, 480_000n]); // BTC moves
    await ptest.mine({ blocks: 1 });
    if ((await runPusher(env)) !== 0) throw new Error("second push did not land");

    // 5. check the relay
    const latest = (await child.readContract({ address: relay, abi: relayAbi, functionName: "latest", args: [1n << 32n] })) as { value: bigint; l1Block: bigint };
    const spot = (await child.readContract({ address: relay, abi: relayAbi, functionName: "latest", args: [(3n << 32n) | 107n] })) as { value: bigint };
    stopRedeemer = true;
    await redeemer;
    if (latest.value !== 480_000n || spot.value !== 57_702_000n) throw new Error(`unexpected relay state: ${latest.value} ${spot.value}`);
    console.log(`e2e: OK: relay has BTC mark ${latest.value} at HyperCore block ${latest.l1Block}, HYPE/USDC spot ${spot.value}`);
  } finally {
    stop();
  }
}

main().then(
  () => process.exit(0),
  (e) => {
    console.error(`e2e: FAILED: ${e instanceof Error ? e.message : e}`);
    process.exit(1);
  },
);
