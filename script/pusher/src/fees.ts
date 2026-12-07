// Pure arithmetic of a push: what to ask for and what to send. No I/O, unit-tested in fees.test.ts.

export type FeeInputs = {
  /** The beacon's floors. */
  minGasLimit: bigint;
  minMaxFeePerGas: bigint;
  /** Child chain (Elysium) base fee now, wei per gas. */
  childBaseFee: bigint;
  /** maxFeePerGas = max(floor, childBaseFee * childFeeMultiplier). */
  childFeeMultiplier: bigint;
  /** Extra child gas above the floor, in basis points. */
  gasLimitMarginBps: bigint;
  /** Submission fee estimated by the Inbox at an inflated parent base fee (see estimateSubmission). */
  submissionFee: bigint;
  /** Push fee owed to the beacon (0 for allow-listed pushers). */
  pushFee: bigint;
};

export type PushParams = {
  gasLimit: bigint;
  maxFeePerGas: bigint;
  /** msg.value: submission + gasLimit * maxFeePerGas + pushFee. The beacon returns any excess on the parent chain. */
  value: bigint;
  /** The child-chain gas escrow inside the deposit: refunded on the child chain for the part that is not used. */
  gasEscrow: bigint;
};

export function pushParams(i: FeeInputs): PushParams {
  const gasLimit = i.minGasLimit + (i.minGasLimit * i.gasLimitMarginBps) / 10_000n;
  const byBase = i.childBaseFee * i.childFeeMultiplier;
  const maxFeePerGas = byBase > i.minMaxFeePerGas ? byBase : i.minMaxFeePerGas;
  const gasEscrow = gasLimit * maxFeePerGas;
  return { gasLimit, maxFeePerGas, gasEscrow, value: i.submissionFee + gasEscrow + i.pushFee };
}

/** Nitro's formula, for planning without an RPC call: (1400 + 6 * dataLength) * baseFee. */
export const submissionFee = (dataLength: bigint, parentBaseFee: bigint) => (1400n + 6n * dataLength) * parentBaseFee;

/** Relay calldata length for n feeds: selector + 4 head words + two uint64[] of n elements. */
export const messageLength = (n: number) => BigInt(4 + 32 * 4 + 2 * 32 * (1 + n));

/** |live - relayed| / relayed in basis points (relayed = 0 counts as an infinite move). */
export function driftBps(live: bigint, relayed: bigint): bigint {
  if (relayed === 0n) return 10n ** 18n;
  const d = live > relayed ? live - relayed : relayed - live;
  return (d * 10_000n) / relayed;
}

/** Hours the balance lasts at `costPerPush` and `pushesPerHour` (Infinity when nothing is spent). */
export function runwayHours(balance: bigint, costPerPush: bigint, pushesPerHour: number): number {
  if (costPerPush === 0n || pushesPerHour <= 0) return Infinity;
  return Number(balance) / (Number(costPerPush) * pushesPerHour);
}
