import { test } from "node:test";
import assert from "node:assert/strict";
import { driftBps, messageLength, pushParams, runwayHours, submissionFee } from "./fees.ts";

test("pushParams: floor wins when the child base fee is low", () => {
  const p = pushParams({
    minGasLimit: 450_000n, minMaxFeePerGas: 50_000_000n, childBaseFee: 10_000_000n, childFeeMultiplier: 2n,
    gasLimitMarginBps: 0n, submissionFee: 1_000n, pushFee: 0n,
  });
  assert.equal(p.maxFeePerGas, 50_000_000n);
  assert.equal(p.gasLimit, 450_000n);
  assert.equal(p.value, 1_000n + 450_000n * 50_000_000n);
});

test("pushParams: base fee times multiplier wins when higher; margin and fee are added", () => {
  const p = pushParams({
    minGasLimit: 100_000n, minMaxFeePerGas: 1n, childBaseFee: 500_000_000n, childFeeMultiplier: 2n,
    gasLimitMarginBps: 1_000n, submissionFee: 7n, pushFee: 5n,
  });
  assert.equal(p.maxFeePerGas, 1_000_000_000n);
  assert.equal(p.gasLimit, 110_000n);
  assert.equal(p.value, 7n + 110_000n * 1_000_000_000n + 5n);
});

test("submission fee formula and message length match the contracts", () => {
  assert.equal(messageLength(6), 580n); // as measured against the real Inbox in test/fork
  assert.equal(submissionFee(580n, 100_000_000n), 488_000_000_000n);
  assert.equal(submissionFee(452n, 1_000_000_000n), 4_112_000_000_000n); // read from Elysium's Inbox
});

test("driftBps", () => {
  assert.equal(driftBps(10_025n, 10_000n), 25n);
  assert.equal(driftBps(9_975n, 10_000n), 25n);
  assert.equal(driftBps(1n, 0n), 10n ** 18n);
});

test("runwayHours", () => {
  assert.equal(runwayHours(60n, 1n, 60), 1);
  assert.equal(runwayHours(1n, 0n, 60), Infinity);
});
