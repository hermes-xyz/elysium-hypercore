// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HyperCoreConformance} from "./HyperCoreConformance.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";

/// @title RemoteConformance
/// @notice Runs the conformance suite against a live node. Every read is an eth_call sent to the node (vm.rpc): the
///         precompiles execute in the node, not in Foundry's EVM, which does not implement them.
///
///             forge test --fork-url <rpc> --match-path 'test/conformance/*' -vv
///         or, without forking:
///             CONFORMANCE_RPC=<rpc> forge test --match-path 'test/conformance/*' -vv
///
///         Without an RPC every test is skipped. If the node has no HyperCore precompiles (eth_call to 0x...0809
///         returns empty data), every test is skipped with that reason.
contract RemoteConformanceTest is HyperCoreConformance {
    string internal _url;
    bool internal _hasFork;

    function setUp() public {
        _url = vm.envOr("CONFORMANCE_RPC", string(""));
        try vm.activeFork() returns (uint256) {
            _hasFork = true;
        } catch {}
    }

    function _rpc(string memory method, string memory params) internal returns (bytes memory) {
        if (bytes(_url).length != 0) return vm.rpc(_url, method, params);
        return vm.rpc(method, params);
    }

    function _tryRpc(string memory method, string memory params) internal returns (bool ok, bytes memory out) {
        if (bytes(_url).length != 0) {
            try vm.rpc(_url, method, params) returns (bytes memory r) {
                return (true, r);
            } catch {
                return (false, "");
            }
        }
        try vm.rpc(method, params) returns (bytes memory r) {
            return (true, r);
        } catch {
            return (false, "");
        }
    }

    function _params(address to, bytes memory input, string memory tag) internal pure returns (string memory) {
        return string.concat('[{"to":"', vm.toString(to), '","data":"', vm.toString(input), '"},"', tag, '"]');
    }

    /// @dev A JSON-RPC quantity: "0x" + hex without leading zeros.
    function _quantity(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0x0";
        bytes memory digits = "0123456789abcdef";
        uint256 len;
        for (uint256 x = v; x != 0; x >>= 4) {
            ++len;
        }
        bytes memory out = new bytes(len + 2);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i; i < len; ++i) {
            out[len + 1 - i] = digits[(v >> (4 * i)) & 0xf];
        }
        return string(out);
    }

    function _available() internal override returns (bool, string memory) {
        if (bytes(_url).length == 0 && !_hasFork) return (false, "no RPC: pass --fork-url or set CONFORMANCE_RPC");
        (bool ok, bytes memory out) = _tryRpc("eth_call", _params(HC.L1_BLOCK_NUMBER, "", "latest"));
        if (!ok || out.length != 32) {
            return (false, "HyperCore precompiles not present on this chain (eth_call to 0x...0809 gave no word)");
        }
        return (true, "");
    }

    function _call(address target, bytes memory input) internal override returns (bool, bytes memory) {
        return _tryRpc("eth_call", _params(target, input, "latest"));
    }

    function _callAt(address target, bytes memory input, uint256 blockNumber)
        internal
        override
        returns (bool, bytes memory)
    {
        return _tryRpc("eth_call", _params(target, input, _quantity(blockNumber)));
    }

    function _probe(bytes memory initCode) internal override returns (bytes memory) {
        // A contract-creation eth_call (no "to"): the probe's constructor runs all reads in one transaction.
        return _rpc("eth_call", string.concat('[{"data":"', vm.toString(initCode), '","gas":"0x989680"},"latest"]'));
    }

    function _blockNumber() internal override returns (uint256) {
        bytes memory r = _rpc("eth_blockNumber", "[]");
        uint256 n;
        for (uint256 i; i < r.length; ++i) {
            n = (n << 8) | uint8(r[i]);
        }
        return n;
    }

    function _wait(uint256 ms) internal override {
        vm.sleep(ms);
    }

    function _referenceL1Block() internal override returns (bool, uint64) {
        string memory ref = vm.envOr("CONFORMANCE_REFERENCE_RPC", string(""));
        if (bytes(ref).length == 0) return (false, 0);
        bytes memory out = vm.rpc(ref, "eth_call", _params(HC.L1_BLOCK_NUMBER, "", "latest"));
        return (true, uint64(abi.decode(out, (uint256))));
    }
}
