# Contributing

Issues and pull requests are welcome, in particular:

- conformance results against other nodes or networks (HyperEVM testnet, an Elysium test deployment);
- corrections to the specification, especially the units of the user-state precompiles (docs/SPEC.md, Q9);
- measurements that update docs/COSTS.md;
- answers to the open questions in docs/SPEC.md, section 13.

## Setup

```bash
./script/install-deps.sh      # forge-std, pinned, into lib/ (no submodules)
forge build
forge test
cd script/pusher && npm ci && npm test
```

## Rules

- `forge fmt --check` and `forge test` must pass; CI runs both, plus the pusher's typecheck and tests.
- Tests that need a network (`test/conformance/RemoteConformance.t.sol`, `test/fork/`) must skip cleanly without one.
- Any change to `HyperCoreRelay.update` or the beacon's message must keep `test_floorCoversWorstCase_32feeds` passing;
  re-measure the gas tables in docs/COSTS.md and README.md if the numbers move.
- The relay must not revert on data it receives from its beacon (see the contract notes): add a skip reason instead.
- Golden vectors are recorded, never edited by hand (`FOUNDRY_PROFILE=record RECORD_VECTORS=1 ...`, see
  docs/CONFORMANCE.md).
- Documentation states facts with their source (a link, a test, or a recorded measurement with its block number).
  Numbers that depend on market conditions are labelled illustrative.
- No secrets, private RPC URLs or production addresses in code, tests, docs or commit messages. `.env` files are
  git-ignored; `.env.example` holds neutral examples only.
- Solidity: `^0.8.24`, NatSpec on public interfaces, custom errors, no upgradeability in the reference contracts.

## License

By contributing you agree that your contributions are licensed under the MIT License (see LICENSE).
