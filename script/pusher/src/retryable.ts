// Retryable ticket identifiers and aliasing (Arbitrum Nitro), for tracking a push on the child chain.
import { concat, getAddress, keccak256, numberToHex, pad, toRlp, type Address, type Hex } from "viem";

export const ALIAS_OFFSET = 0x1111000000000000000000000000000000001111n;
const MASK_160 = (1n << 160n) - 1n;

/** The child-chain `msg.sender` of a message sent by `parent` through the Inbox. */
export const applyL1ToL2Alias = (parent: Address): Address =>
  getAddress(numberToHex((BigInt(parent) + ALIAS_OFFSET) & MASK_160, { size: 20 }));

/** Minimal big-endian bytes of a number ("0x" for zero), as RLP integer fields require. */
const num = (v: bigint): Hex => (v === 0n ? "0x" : numberToHex(v).length % 2 === 1 ? (`0x0${numberToHex(v).slice(2)}` as Hex) : numberToHex(v));

export type SubmitRetryable = {
  childChainId: bigint;
  /** The Inbox's message number (the beacon's Pushed.messageNum). */
  messageNumber: bigint;
  /** The ALIASED parent-chain sender (for a beacon: applyL1ToL2Alias(beacon)). */
  from: Address;
  /** block.basefee of the parent-chain block that included the push. */
  parentBaseFee: bigint;
  /** msg.value forwarded to the Inbox: submission + gasLimit * maxFeePerGas. */
  deposit: bigint;
  maxFeePerGas: bigint;
  gasLimit: bigint;
  to: Address;
  childCallValue: bigint;
  callValueRefundAddress: Address;
  maxSubmissionFee: bigint;
  excessFeeRefundAddress: Address;
  data: Hex;
};

/**
 * The ticket id: the hash of the child chain's ArbitrumSubmitRetryableTx (type 0x69), computed from the message
 * fields. Same construction as the Arbitrum SDK's ParentToChildMessage.calculateSubmitRetryableId. The id is what
 * ArbRetryableTx (0x6E) takes for getTimeout / redeem, and the auto-redeem's receipt is found from it.
 */
export function submitRetryableId(m: SubmitRetryable): Hex {
  const fields: Hex[] = [
    num(m.childChainId),
    pad(num(m.messageNumber) === "0x" ? "0x00" : num(m.messageNumber), { size: 32 }),
    m.from,
    num(m.parentBaseFee),
    num(m.deposit),
    num(m.maxFeePerGas),
    num(m.gasLimit),
    BigInt(m.to) === 0n ? "0x" : m.to,
    num(m.childCallValue),
    m.callValueRefundAddress,
    num(m.maxSubmissionFee),
    m.excessFeeRefundAddress,
    m.data,
  ];
  return keccak256(concat(["0x69", toRlp(fields)]));
}
