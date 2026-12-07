// A transaction sender that tracks transactions by NONCE and by locally computed HASH, never by the RPC's answer alone.
//
// Why: some nodes (HyperEVM's public RPC among them, at times) answer eth_sendRawTransaction with an error or a
// timeout although the transaction was accepted and is later mined. A sender that retries on error with a fresh
// nonce then double-sends; one that gives up leaves a gap or loses track of a mined push. This sender:
//   1. assigns nonces itself (starting from the pending count),
//   2. signs locally, so it knows the transaction hash before broadcasting,
//   3. after a send error, waits for either a receipt for that hash or the account's mined nonce passing it,
//   4. only frees the nonce for reuse when neither happens within `confirmTimeoutMs`.
import {
  keccak256,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type TransactionReceipt,
  type WalletClient,
} from "viem";

export type SendResult =
  | { status: "mined"; hash: Hex; receipt: TransactionReceipt }
  | { status: "unknown"; hash: Hex; reason: string } // the nonce was consumed but not by this hash (replaced?)
  | { status: "dropped"; hash: Hex; reason: string }; // never mined: the nonce is free again

export class NonceSender {
  private next?: number;

  constructor(
    private readonly pub: PublicClient,
    private readonly wallet: WalletClient,
    private readonly account: Account,
    private readonly chain: Chain,
    private readonly log: (m: string) => void,
    private readonly confirmTimeoutMs = 90_000,
  ) {}

  get address(): Address {
    return this.account.address;
  }

  private async nonce(): Promise<number> {
    if (this.next === undefined) {
      this.next = await this.pub.getTransactionCount({ address: this.account.address, blockTag: "pending" });
    }
    return this.next;
  }

  async send(tx: { to: Address; data: Hex; value: bigint; gas: bigint; maxFeePerGas: bigint; maxPriorityFeePerGas: bigint }): Promise<SendResult> {
    const nonce = await this.nonce();
    const request = { ...tx, nonce, chain: this.chain, account: this.account, type: "eip1559" as const };
    const signed = await this.wallet.signTransaction(request as never);
    const hash = keccak256(signed);
    this.next = nonce + 1; // reserved until proven unused

    try {
      await this.pub.sendRawTransaction({ serializedTransaction: signed });
    } catch (e) {
      // Do NOT retry with a new nonce: the transaction may have been accepted anyway.
      this.log(`send returned an error for nonce ${nonce} (${short(e)}); tracking ${hash} by hash and nonce`);
    }
    return this.track(hash, nonce);
  }

  private async track(hash: Hex, nonce: number): Promise<SendResult> {
    const deadline = Date.now() + this.confirmTimeoutMs;
    while (Date.now() < deadline) {
      const receipt = await this.pub.getTransactionReceipt({ hash }).catch(() => undefined);
      if (receipt) return { status: "mined", hash, receipt };
      const mined = await this.pub.getTransactionCount({ address: this.account.address, blockTag: "latest" }).catch(() => undefined);
      if (mined !== undefined && mined > nonce) {
        // The nonce is used. Give the receipt a moment to become visible (load-balanced RPCs lag) before concluding.
        await sleep(2_000);
        const late = await this.pub.getTransactionReceipt({ hash }).catch(() => undefined);
        if (late) return { status: "mined", hash, receipt: late };
        return { status: "unknown", hash, reason: `nonce ${nonce} consumed by another transaction` };
      }
      await sleep(1_000);
    }
    // Neither mined nor consumed: re-sync the nonce from the node so the next send can reuse it.
    this.next = undefined;
    return { status: "dropped", hash, reason: `not mined within ${this.confirmTimeoutMs} ms` };
  }
}

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

/** First line of an error, with URLs removed (an RPC URL may embed an API key). */
export function short(e: unknown): string {
  const m = e instanceof Error ? e.message : String(e);
  return (m.split("\n")[0] ?? "").replace(/https?:\/\/\S+/g, "<url>").slice(0, 200);
}
