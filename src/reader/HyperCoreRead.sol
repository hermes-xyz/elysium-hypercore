// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHyperCoreReader} from "../interfaces/IHyperCoreReader.sol";
import {IHyperCoreRelay} from "../interfaces/IHyperCoreRelay.sol";
import {HyperCorePrecompiles} from "../lib/HyperCorePrecompiles.sol";
import {Feeds} from "../lib/Feeds.sol";

/// @title HyperCoreRead
/// @notice Backend selection and reads, as internal functions (inlined into the calling contract). HyperCoreReader is
///         the same logic as a deployable contract.
///
///         Selection (Mode.Auto): every read first static-calls the l1BlockNumber precompile (0x809) with a bounded
///         gas cap. If it succeeds with exactly 32 bytes the chain has native HyperCore reads and the value is read
///         from the native precompile; otherwise (the account is empty, so the call succeeds with 0 bytes) the value
///         comes from the relay. The probe is not an extra cost on the native path: its result is the `l1Block` that
///         the Reading carries anyway. It is safe to evaluate on every call because nobody can deploy code at
///         0x...0809 on an EVM chain: only the chain itself can place a precompile there.
///
///         Once a chain exposes native reads, Auto uses them exclusively: a failing native read (e.g. an unknown
///         index) reverts, it does not fall back to the relay, so one deployment never mixes two sources for the same
///         feed. Use Mode.RelayOnly to keep reading the relay after native reads appear (for example until the
///         native implementation has been reviewed), and Mode.NativeOnly where no relay exists.
library HyperCoreRead {
    enum Mode {
        Auto,
        NativeOnly,
        RelayOnly
    }

    error NoBackend();
    error NoReading(uint64 feed);
    error TooOld(uint256 age, uint256 maxAge);

    /// @notice The backend that serves reads now and, for Native, the current HyperCore block.
    function backend(Mode mode, address relay)
        internal
        view
        returns (IHyperCoreReader.Backend b, uint64 nativeL1Block)
    {
        if (mode != Mode.RelayOnly) {
            (bool ok, uint64 l1) = HyperCorePrecompiles.tryL1BlockNumber();
            if (ok) return (IHyperCoreReader.Backend.Native, l1);
        }
        if (mode != Mode.NativeOnly && relay != address(0)) return (IHyperCoreReader.Backend.Relay, 0);
        return (IHyperCoreReader.Backend.None, 0);
    }

    /// @notice The current value of `feed` (Feeds.mark / oracle / spot) from the selected backend.
    function read(Mode mode, address relay, uint64 feed) internal view returns (IHyperCoreReader.Reading memory r) {
        (IHyperCoreReader.Backend b, uint64 l1) = backend(mode, relay);
        if (b == IHyperCoreReader.Backend.Native) {
            address pc = Feeds.precompileOf(feed);
            bytes memory input = abi.encode(Feeds.indexOf(feed));
            (bool ok, uint64 v) = HyperCorePrecompiles.tryReadUint64(pc, input);
            if (!ok) revert HyperCorePrecompiles.PrecompileCallFailed(pc, input);
            return IHyperCoreReader.Reading(v, l1, uint64(block.timestamp), b);
        }
        if (b == IHyperCoreReader.Backend.Relay) {
            IHyperCoreRelay.Reading memory x = IHyperCoreRelay(relay).latest(feed);
            if (x.l1Block == 0) revert NoReading(feed);
            return IHyperCoreReader.Reading(x.value, x.l1Block, x.readAt, b);
        }
        revert NoBackend();
    }

    /// @notice The HyperCore block number: native, or the newest message the relay stored.
    function l1BlockNumber(Mode mode, address relay) internal view returns (IHyperCoreReader.Reading memory) {
        (IHyperCoreReader.Backend b, uint64 l1) = backend(mode, relay);
        if (b == IHyperCoreReader.Backend.Native) return IHyperCoreReader.Reading(l1, l1, uint64(block.timestamp), b);
        if (b == IHyperCoreReader.Backend.Relay) {
            (uint64 rl1, uint64 readAt,) = IHyperCoreRelay(relay).latestMessage();
            if (rl1 == 0) revert NoReading(0);
            return IHyperCoreReader.Reading(rl1, rl1, readAt, b);
        }
        revert NoBackend();
    }

    /// @notice Seconds since the reading was taken (0 if it claims to be from the future).
    function age(IHyperCoreReader.Reading memory r) internal view returns (uint256) {
        return block.timestamp > r.observedAt ? block.timestamp - r.observedAt : 0;
    }

    /// @notice Reverts unless the reading is at most `maxAge` seconds old. The age bound is the consumer's decision:
    ///         it depends on what the price is used for (a liquidation tolerates less than a display).
    function requireFresh(IHyperCoreReader.Reading memory r, uint256 maxAge) internal view returns (uint64 value) {
        uint256 a = age(r);
        if (a > maxAge) revert TooOld(a, maxAge);
        return r.value;
    }
}
