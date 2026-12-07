// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {HyperCoreUnits} from "../../src/lib/HyperCoreUnits.sol";
import {ConsistencyProbe} from "./ConsistencyProbe.sol";

/// @title HyperCoreConformance
/// @notice The conformance suite for an implementation of the HyperCore read precompiles (docs/SPEC.md,
///         docs/CONFORMANCE.md). Each test is one requirement, numbered as in docs/CONFORMANCE.md.
///
///         The suite is written against three backend hooks so the same requirements run:
///         - against a live node (RemoteConformance.t.sol): every call is an eth_call sent to the node, because
///           Foundry's own EVM does not implement HyperCore precompiles (on a fork, a staticcall to 0x806 executes
///           locally and succeeds with EMPTY output, like on a chain without them);
///         - in-process against mocks (MockConformance.t.sol), which checks the suite itself in CI.
///
///         Configuration (environment variables, all optional):
///           CONFORMANCE_PERPS            comma-separated perp indexes to test           (default 0,1,159)
///           CONFORMANCE_SPOTS            comma-separated spot indexes to test           (default 107)
///           CONFORMANCE_UNKNOWN_INDEX    an index that must not exist                    (default 4000000000)
///           CONFORMANCE_CROSS_PERP       perp of a pair listed both as perp and spot    (default 159, HYPE)
///           CONFORMANCE_CROSS_SPOT       the matching spot market                       (default 107, HYPE/USDC)
///           CONFORMANCE_MAINNET_METADATA check Hyperliquid mainnet asset metadata        (default true)
///           CONFORMANCE_WAIT_MS          wait between samples for C12                   (default 3000)
///           CONFORMANCE_MAX_LAG_BLOCKS   max HyperCore-block lag vs the reference (C13) (default 1300, ~100 s)
///           CONFORMANCE_REFERENCE_RPC    a reference node (HyperEVM) for C13             (default: C13 skipped)
///           CONFORMANCE_LEVEL            2 also runs the determinism tests (D01)         (default 1)
abstract contract HyperCoreConformance is Test {
    // ---------------------------------------------------------------------------------------------------------------
    // Backend hooks
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Whether the implementation under test is reachable and has the precompiles; if not, why.
    function _available() internal virtual returns (bool ok, string memory reason);

    /// @dev One call at the latest block, as an eth_call (remote) or staticcall (in-process).
    function _call(address target, bytes memory input) internal virtual returns (bool ok, bytes memory out);

    /// @dev One call at a given block of the chain under test (determinism tests). Returns ok=false if unsupported.
    function _callAt(address target, bytes memory input, uint256 blockNumber)
        internal
        virtual
        returns (bool ok, bytes memory out);

    /// @dev Runs ConsistencyProbe (all calls in ONE transaction) and returns its raw result.
    function _probe(bytes memory initCode) internal virtual returns (bytes memory);

    /// @dev The chain-under-test's latest block number.
    function _blockNumber() internal virtual returns (uint256);

    /// @dev Lets time pass on the chain under test.
    function _wait(uint256 ms) internal virtual;

    /// @dev l1BlockNumber on the reference node, if one is configured.
    function _referenceL1Block() internal virtual returns (bool configured, uint64 l1Block);

    // ---------------------------------------------------------------------------------------------------------------
    // Configuration
    // ---------------------------------------------------------------------------------------------------------------

    function _perps() internal view returns (uint256[] memory) {
        uint256[] memory d = new uint256[](3);
        (d[0], d[1], d[2]) = (0, 1, 159);
        return vm.envOr("CONFORMANCE_PERPS", ",", d);
    }

    function _spots() internal view returns (uint256[] memory) {
        uint256[] memory d = new uint256[](1);
        d[0] = 107;
        return vm.envOr("CONFORMANCE_SPOTS", ",", d);
    }

    function _unknown() internal view returns (uint32) {
        return uint32(vm.envOr("CONFORMANCE_UNKNOWN_INDEX", uint256(4_000_000_000)));
    }

    function _mainnetMetadata() internal view returns (bool) {
        return vm.envOr("CONFORMANCE_MAINNET_METADATA", true);
    }

    modifier requiresImplementation() {
        (bool ok, string memory reason) = _available();
        if (!ok) {
            vm.skip(true, reason);
            return;
        }
        _;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _scalar(address target, bytes memory input) internal returns (uint64) {
        (bool ok, bytes memory out) = _call(target, input);
        assertTrue(ok, string.concat("call failed: ", vm.toString(target), " ", vm.toString(input)));
        assertEq(out.length, 32, "scalar output must be exactly one 32-byte word");
        uint256 word = abi.decode(out, (uint256));
        assertLe(word, type(uint64).max, "scalar output must fit in uint64 (upper 192 bits zero)");
        return uint64(word);
    }

    function _struct(address target, bytes memory input) internal returns (bytes memory out) {
        bool ok;
        (ok, out) = _call(target, input);
        assertTrue(ok, string.concat("call failed: ", vm.toString(target), " ", vm.toString(input)));
        assertGt(out.length, 0, "struct output must not be empty");
        assertEq(out.length % 32, 0, "ABI output length must be a multiple of 32");
    }

    function _perpInfo(uint32 perp) internal returns (HC.PerpAssetInfo memory) {
        return abi.decode(_struct(HC.PERP_ASSET_INFO, abi.encode(perp)), (HC.PerpAssetInfo));
    }

    function _runProbe(address[] memory targets, bytes[] memory inputs, uint256 gasCap)
        internal
        returns (bool[] memory oks, bytes[] memory outs, uint256[] memory gasUsed)
    {
        bytes memory init = abi.encodePacked(type(ConsistencyProbe).creationCode, abi.encode(targets, inputs, gasCap));
        bytes memory raw = _probe(init);
        assertGt(raw.length, 1, "probe returned nothing");
        assertEq(uint8(raw[0]), 0, "probe marker");
        bytes memory body = new bytes(raw.length - 1);
        for (uint256 i; i < body.length; ++i) {
            body[i] = raw[i + 1];
        }
        (oks, outs, gasUsed,,) = abi.decode(body, (bool[], bytes[], uint256[], uint256, uint256));
    }

    function _within(uint256 a, uint256 b, uint256 bps) internal pure returns (bool) {
        uint256 hi = a > b ? a : b;
        uint256 lo = a > b ? b : a;
        return (hi - lo) * 10_000 <= lo * bps;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // C01-C04: encodings of the scalar reads
    // ---------------------------------------------------------------------------------------------------------------

    /// C01: l1BlockNumber takes empty input and returns one word that fits uint64 and is non-zero.
    function test_C01_l1BlockNumber_encoding() public requiresImplementation {
        uint64 l1 = _scalar(HC.L1_BLOCK_NUMBER, "");
        assertGt(l1, 0, "l1BlockNumber must be non-zero");
        console.log("C01 l1BlockNumber", l1);
    }

    /// C02: markPx(uint32) returns one non-zero uint64 word for every configured perp.
    function test_C02_markPx_encoding() public requiresImplementation {
        uint256[] memory perps = _perps();
        for (uint256 i; i < perps.length; ++i) {
            uint64 px = _scalar(HC.MARK_PX, abi.encode(uint32(perps[i])));
            assertGt(px, 0, "markPx must be non-zero for a listed perp");
            console.log("C02 markPx", perps[i], px);
        }
    }

    /// C03: oraclePx(uint32) returns one non-zero uint64 word for every configured perp.
    function test_C03_oraclePx_encoding() public requiresImplementation {
        uint256[] memory perps = _perps();
        for (uint256 i; i < perps.length; ++i) {
            uint64 px = _scalar(HC.ORACLE_PX, abi.encode(uint32(perps[i])));
            assertGt(px, 0, "oraclePx must be non-zero for a listed perp");
            console.log("C03 oraclePx", perps[i], px);
        }
    }

    /// C04: spotPx(uint32) returns one non-zero uint64 word for every configured spot market.
    function test_C04_spotPx_encoding() public requiresImplementation {
        uint256[] memory spots = _spots();
        for (uint256 i; i < spots.length; ++i) {
            uint64 px = _scalar(HC.SPOT_PX, abi.encode(uint32(spots[i])));
            assertGt(px, 0, "spotPx must be non-zero for a listed spot market");
            console.log("C04 spotPx", spots[i], px);
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // C05-C07: struct decoding and decimals
    // ---------------------------------------------------------------------------------------------------------------

    /// C05: perpAssetInfo decodes as L1Read.PerpAssetInfo; szDecimals <= 6; on mainnet, known metadata.
    function test_C05_perpAssetInfo_decodes() public requiresImplementation {
        uint256[] memory perps = _perps();
        for (uint256 i; i < perps.length; ++i) {
            HC.PerpAssetInfo memory info = _perpInfo(uint32(perps[i]));
            assertGt(bytes(info.coin).length, 0, "coin must be non-empty");
            assertLe(info.szDecimals, 6, "perp szDecimals must be <= 6");
            assertGt(info.maxLeverage, 0, "maxLeverage must be > 0");
            console.log("C05 perp", perps[i], info.coin, info.szDecimals);
        }
        if (_mainnetMetadata()) {
            HC.PerpAssetInfo memory btc = _perpInfo(0);
            assertEq(btc.coin, "BTC");
            assertEq(btc.szDecimals, 5);
            HC.PerpAssetInfo memory eth = _perpInfo(1);
            assertEq(eth.coin, "ETH");
            assertEq(eth.szDecimals, 4);
        }
    }

    /// C06: spotInfo and tokenInfo decode as L1Read.SpotInfo / TokenInfo; base szDecimals <= 8.
    function test_C06_spotAndTokenInfo_decode() public requiresImplementation {
        uint256[] memory spots = _spots();
        for (uint256 i; i < spots.length; ++i) {
            HC.SpotInfo memory s = abi.decode(_struct(HC.SPOT_INFO, abi.encode(uint32(spots[i]))), (HC.SpotInfo));
            HC.TokenInfo memory base =
                abi.decode(_struct(HC.TOKEN_INFO, abi.encode(uint32(s.tokens[0]))), (HC.TokenInfo));
            assertGt(bytes(base.name).length, 0, "token name must be non-empty");
            assertLe(base.szDecimals, 8, "spot base szDecimals must be <= 8");
            console.log("C06 spot", spots[i], s.name, base.name);
        }
        if (_mainnetMetadata()) {
            HC.SpotInfo memory hypeUsdc = abi.decode(_struct(HC.SPOT_INFO, abi.encode(uint32(107))), (HC.SpotInfo));
            assertEq(hypeUsdc.tokens[0], 150);
            assertEq(hypeUsdc.tokens[1], 0);
            HC.TokenInfo memory hype = abi.decode(_struct(HC.TOKEN_INFO, abi.encode(uint32(150))), (HC.TokenInfo));
            assertEq(hype.name, "HYPE");
            assertEq(hype.szDecimals, 2);
        }
    }

    /// C07: mark, oracle and BBO are in the same raw units (mark within 5% of oracle and of the BBO), and the perp
    ///      and spot scaling conventions agree: one asset priced as a perp (raw / 10^(6 - szDecimals)) and as a spot
    ///      market (raw / 10^(8 - baseSzDecimals)) gives the same price within 5%.
    function test_C07_decimals_consistent() public requiresImplementation {
        uint256[] memory perps = _perps();
        for (uint256 i; i < perps.length; ++i) {
            uint32 p = uint32(perps[i]);
            uint64 mark = _scalar(HC.MARK_PX, abi.encode(p));
            uint64 oracle = _scalar(HC.ORACLE_PX, abi.encode(p));
            assertTrue(_within(mark, oracle, 500), "mark and oracle differ by more than 5%");
            HC.Bbo memory b = abi.decode(_struct(HC.BBO, abi.encode(p)), (HC.Bbo));
            assertLe(b.bid, b.ask, "bid must not exceed ask");
            assertTrue(_within(mark, b.bid, 500) && _within(mark, b.ask, 500), "mark and BBO differ by more than 5%");
        }
        uint32 crossPerp = uint32(vm.envOr("CONFORMANCE_CROSS_PERP", uint256(159)));
        uint32 crossSpot = uint32(vm.envOr("CONFORMANCE_CROSS_SPOT", uint256(107)));
        uint256 perpWad =
            HyperCoreUnits.perpPxToWad(_scalar(HC.MARK_PX, abi.encode(crossPerp)), _perpInfo(crossPerp).szDecimals);
        HC.SpotInfo memory s = abi.decode(_struct(HC.SPOT_INFO, abi.encode(crossSpot)), (HC.SpotInfo));
        HC.TokenInfo memory base = abi.decode(_struct(HC.TOKEN_INFO, abi.encode(uint32(s.tokens[0]))), (HC.TokenInfo));
        uint256 spotWad = HyperCoreUnits.spotPxToWad(_scalar(HC.SPOT_PX, abi.encode(crossSpot)), base.szDecimals);
        console.log("C07 perp price (wad)", perpWad);
        console.log("C07 spot price (wad)", spotWad);
        assertTrue(_within(perpWad, spotWad, 500), "perp and spot scalings disagree by more than 5%");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // C08-C10: failure behaviour
    // ---------------------------------------------------------------------------------------------------------------

    /// C08: an unknown index FAILS (it must not return zero or a default struct).
    function test_C08_unknownIndex_fails() public requiresImplementation {
        bytes memory input = abi.encode(_unknown());
        address[4] memory targets = [HC.MARK_PX, HC.ORACLE_PX, HC.SPOT_PX, HC.PERP_ASSET_INFO];
        for (uint256 i; i < targets.length; ++i) {
            (bool ok,) = _call(targets[i], input);
            assertFalse(ok, string.concat("unknown index must fail at ", vm.toString(targets[i])));
        }
    }

    /// C09: malformed input FAILS: empty input to markPx, a 31-byte input, and an input to l1BlockNumber is ignored
    ///      or rejected but never changes the answer's shape.
    function test_C09_malformedInput_fails() public requiresImplementation {
        (bool ok,) = _call(HC.MARK_PX, "");
        assertFalse(ok, "markPx with empty input must fail");
        (ok,) = _call(HC.MARK_PX, new bytes(31));
        assertFalse(ok, "markPx with a 31-byte input must fail");
        bytes memory out;
        (ok, out) = _call(HC.L1_BLOCK_NUMBER, abi.encode(uint256(1)));
        if (ok) assertEq(out.length, 32, "l1BlockNumber output shape must not depend on input");
    }

    /// C10: inside a transaction, a failing read returns failure to the CALLER (the caller's frame continues) and
    ///      costs at most the gas forwarded to it. The gas a failure consumes is logged (HyperEVM: all of it).
    function test_C10_failureIsContainedInCallFrame() public requiresImplementation {
        address[] memory t = new address[](2);
        bytes[] memory inp = new bytes[](2);
        (t[0], inp[0]) = (HC.MARK_PX, abi.encode(_unknown()));
        (t[1], inp[1]) = (HC.L1_BLOCK_NUMBER, "");
        uint256 cap = 50_000;
        (bool[] memory oks,, uint256[] memory gasUsed) = _runProbe(t, inp, cap);
        assertFalse(oks[0], "unknown index must fail inside a transaction too");
        assertTrue(oks[1], "the transaction must continue after a failed read");
        assertLe(gasUsed[0], cap + 5000, "a failed read must not cost more than the gas forwarded");
        console.log("C10 gas consumed by a failed read (cap 50000)", gasUsed[0]);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // C11-C14: consistency, monotonicity, freshness, gas
    // ---------------------------------------------------------------------------------------------------------------

    /// C11: all reads in one transaction reflect the same HyperCore state: l1BlockNumber, markPx and oraclePx read
    ///      twice in one transaction return identical values.
    function test_C11_consistentWithinOneTransaction() public requiresImplementation {
        uint32 p = uint32(_perps()[0]);
        address[] memory t = new address[](6);
        bytes[] memory inp = new bytes[](6);
        (t[0], inp[0]) = (HC.L1_BLOCK_NUMBER, "");
        (t[1], inp[1]) = (HC.MARK_PX, abi.encode(p));
        (t[2], inp[2]) = (HC.ORACLE_PX, abi.encode(p));
        (t[3], inp[3]) = (HC.MARK_PX, abi.encode(p));
        (t[4], inp[4]) = (HC.ORACLE_PX, abi.encode(p));
        (t[5], inp[5]) = (HC.L1_BLOCK_NUMBER, "");
        (bool[] memory oks, bytes[] memory outs,) = _runProbe(t, inp, 50_000);
        for (uint256 i; i < oks.length; ++i) {
            assertTrue(oks[i], "probe read failed");
        }
        assertEq(outs[0], outs[5], "l1BlockNumber changed within one transaction");
        assertEq(outs[1], outs[3], "markPx changed within one transaction");
        assertEq(outs[2], outs[4], "oraclePx changed within one transaction");
    }

    /// C12: l1BlockNumber never decreases and keeps advancing: two samples CONFORMANCE_WAIT_MS apart (at the latest
    ///      block each time) satisfy second > first.
    function test_C12_l1BlockMonotonicAndAdvancing() public requiresImplementation {
        uint64 a = _scalar(HC.L1_BLOCK_NUMBER, "");
        uint256 blockA = _blockNumber();
        _wait(vm.envOr("CONFORMANCE_WAIT_MS", uint256(3000)));
        uint64 b = _scalar(HC.L1_BLOCK_NUMBER, "");
        uint256 blockB = _blockNumber();
        console.log("C12 l1BlockNumber", a, b);
        console.log("C12 chain block", blockA, blockB);
        assertGe(blockB, blockA, "chain head went backwards (load-balanced RPC?)");
        assertGt(b, a, "l1BlockNumber did not advance");
    }

    /// C13: freshness. The HyperCore block the chain under test exposes lags the reference node's by at most
    ///      CONFORMANCE_MAX_LAG_BLOCKS (HyperCore produces roughly 10-15 blocks per second; see docs/SPEC.md).
    function test_C13_freshnessAgainstReference() public requiresImplementation {
        uint64 tested = _scalar(HC.L1_BLOCK_NUMBER, "");
        (bool configured, uint64 ref) = _referenceL1Block();
        if (!configured) {
            vm.skip(true, "CONFORMANCE_REFERENCE_RPC not set");
            return;
        }
        uint256 lag = ref > tested ? ref - tested : 0;
        console.log("C13 reference / tested / lag (HyperCore blocks)", ref, tested, lag);
        assertLe(lag, vm.envOr("CONFORMANCE_MAX_LAG_BLOCKS", uint256(1300)), "HyperCore view lags the reference");
    }

    /// C14: a scalar read costs less than HyperCorePrecompiles.SCALAR_GAS (the cap libraries forward), including the
    ///      CALL overhead; logged per precompile.
    function test_C14_scalarGasWithinLibraryCap() public requiresImplementation {
        uint32 p = uint32(_perps()[0]);
        address[] memory t = new address[](4);
        bytes[] memory inp = new bytes[](4);
        (t[0], inp[0]) = (HC.L1_BLOCK_NUMBER, "");
        (t[1], inp[1]) = (HC.MARK_PX, abi.encode(p));
        (t[2], inp[2]) = (HC.ORACLE_PX, abi.encode(p));
        (t[3], inp[3]) = (HC.SPOT_PX, abi.encode(uint32(_spots()[0])));
        (bool[] memory oks,, uint256[] memory gasUsed) = _runProbe(t, inp, HC.SCALAR_GAS);
        for (uint256 i; i < t.length; ++i) {
            assertTrue(oks[i], "read failed under the library gas cap");
            assertLt(gasUsed[i], HC.SCALAR_GAS, "read costs more than the library gas cap");
            console.log("C14 gas", t[i], gasUsed[i]);
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Level 2: determinism (docs/SPEC.md, "Determinism"). Opt-in: CONFORMANCE_LEVEL=2.
    // ---------------------------------------------------------------------------------------------------------------

    /// D01: a read at a PAST block is reproducible: the same eth_call at the same block number returns the same value
    ///      when repeated later. Required for an Orbit chain (validators re-execute history); HyperEVM's public RPC
    ///      answers past-block reads with the current HyperCore state, so D01 is not expected to pass there.
    function test_D01_historicalReadsAreReproducible() public requiresImplementation {
        if (vm.envOr("CONFORMANCE_LEVEL", uint256(1)) < 2) {
            vm.skip(true, "level 2 only (CONFORMANCE_LEVEL=2)");
            return;
        }
        uint256 past = _blockNumber() - 5;
        (bool ok1, bytes memory a) = _callAt(HC.L1_BLOCK_NUMBER, "", past);
        (bool ok2, bytes memory m1) = _callAt(HC.MARK_PX, abi.encode(uint32(_perps()[0])), past);
        _wait(vm.envOr("CONFORMANCE_WAIT_MS", uint256(3000)));
        (bool ok3, bytes memory b) = _callAt(HC.L1_BLOCK_NUMBER, "", past);
        (bool ok4, bytes memory m2) = _callAt(HC.MARK_PX, abi.encode(uint32(_perps()[0])), past);
        assertTrue(ok1 && ok2 && ok3 && ok4, "past-block reads must be served");
        assertEq(a, b, "l1BlockNumber at a past block changed between two queries");
        assertEq(m1, m2, "markPx at a past block changed between two queries");
    }
}
