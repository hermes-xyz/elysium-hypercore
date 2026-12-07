// Minimal ABIs used by the pusher (kept by hand so the pusher does not depend on a Foundry build).
import { parseAbi } from "viem";

export const beaconAbi = parseAbi([
  "function push(uint256 gasLimit, uint256 maxFeePerGas, address refundTo) payable returns (uint256)",
  "function read() view returns (uint64[] feeds, uint64[] values, uint64 l1Block)",
  "function feeds() view returns (uint64[])",
  "function minGasLimit() view returns (uint256)",
  "function minMaxFeePerGas() view returns (uint256)",
  "function messageLength() view returns (uint256)",
  "function inbox() view returns (address)",
  "function relay() view returns (address)",
  "function isPusher(address) view returns (bool)",
  "function permissionless() view returns (bool)",
  "function pushFee() view returns (uint256)",
  "function minInterval() view returns (uint64)",
  "function lastPushAt() view returns (uint64)",
  "event Pushed(uint256 indexed messageNum, address indexed pusher, uint64 l1Block, uint64 readAt, uint64[] feeds, uint64[] values, uint256 submissionCost)",
]);

export const relayAbi = parseAbi([
  "struct Reading { uint64 value; uint64 l1Block; uint64 readAt; uint64 arrivedAt; }",
  "function latest(uint64 feed) view returns (Reading)",
  "function latestMessage() view returns (uint64 l1Block, uint64 readAt, uint64 arrivedAt)",
  "function beacon() view returns (address)",
  "event ReadingSkipped(uint64 indexed feed, uint64 l1Block, uint64 readAt, uint8 reason)",
  "event MessageSkipped(uint64 l1Block, uint64 readAt, uint8 reason)",
]);

export const inboxAbi = parseAbi([
  "function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) view returns (uint256)",
]);

/** Nitro's ArbRetryableTx precompile on the child chain. */
export const ARB_RETRYABLE_TX = "0x000000000000000000000000000000000000006E" as const;
export const arbRetryableTxAbi = parseAbi([
  "function getTimeout(bytes32 ticketId) view returns (uint256)",
  "function redeem(bytes32 ticketId) returns (bytes32)",
]);
