// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {ConsistencyProbe} from "./ConsistencyProbe.sol";

/// @title RecordVectors
/// @notice Records the golden test vectors (test/conformance/vectors/hyperevm-mainnet.json) from a live HyperEVM node.
///         All calls run in ONE eth_call (ConsistencyProbe), so every value reflects the same HyperCore block.
///         Skipped unless RECORD_VECTORS=1:
///
///             FOUNDRY_PROFILE=record RECORD_VECTORS=1 forge test \
///                 --fork-url https://rpc.hyperliquid.xyz/evm --match-contract RecordVectors -vv
///
///         (the `record` profile grants write access to the vectors directory).
contract RecordVectorsTest is Test {
    struct Call {
        string name;
        address target;
        bytes input;
        uint8 kind; // 0 struct/other, 1 perp price, 2 spot price
        uint8 szDecimals; // for prices
    }

    function test_record() public {
        if (!vm.envOr("RECORD_VECTORS", false)) {
            vm.skip(true, "set RECORD_VECTORS=1 (and --fork-url) to record");
            return;
        }
        Call[] memory c = new Call[](16);
        c[0] = Call("l1BlockNumber()", HC.L1_BLOCK_NUMBER, "", 0, 0);
        c[1] = Call("markPx(0)", HC.MARK_PX, abi.encode(uint32(0)), 1, 5);
        c[2] = Call("oraclePx(0)", HC.ORACLE_PX, abi.encode(uint32(0)), 1, 5);
        c[3] = Call("markPx(1)", HC.MARK_PX, abi.encode(uint32(1)), 1, 4);
        c[4] = Call("oraclePx(1)", HC.ORACLE_PX, abi.encode(uint32(1)), 1, 4);
        c[5] = Call("markPx(159)", HC.MARK_PX, abi.encode(uint32(159)), 1, 2);
        c[6] = Call("oraclePx(159)", HC.ORACLE_PX, abi.encode(uint32(159)), 1, 2);
        c[7] = Call("spotPx(107)", HC.SPOT_PX, abi.encode(uint32(107)), 2, 2);
        c[8] = Call("bbo(0)", HC.BBO, abi.encode(uint32(0)), 0, 0);
        c[9] = Call("perpAssetInfo(0)", HC.PERP_ASSET_INFO, abi.encode(uint32(0)), 0, 0);
        c[10] = Call("perpAssetInfo(1)", HC.PERP_ASSET_INFO, abi.encode(uint32(1)), 0, 0);
        c[11] = Call("perpAssetInfo(159)", HC.PERP_ASSET_INFO, abi.encode(uint32(159)), 0, 0);
        c[12] = Call("spotInfo(107)", HC.SPOT_INFO, abi.encode(uint32(107)), 0, 0);
        c[13] = Call("tokenInfo(150)", HC.TOKEN_INFO, abi.encode(uint32(150)), 0, 0);
        c[14] = Call("markPx(4000000000)", HC.MARK_PX, abi.encode(uint32(4_000_000_000)), 0, 0);
        c[15] = Call("markPx(<empty input>)", HC.MARK_PX, "", 0, 0);

        address[] memory targets = new address[](c.length);
        bytes[] memory inputs = new bytes[](c.length);
        for (uint256 i; i < c.length; ++i) {
            (targets[i], inputs[i]) = (c[i].target, c[i].input);
        }
        bytes memory init =
            abi.encodePacked(type(ConsistencyProbe).creationCode, abi.encode(targets, inputs, uint256(250_000)));
        bytes memory raw =
            vm.rpc("eth_call", string.concat('[{"data":"', vm.toString(init), '","gas":"0x989680"},"latest"]'));
        bytes memory body = new bytes(raw.length - 1);
        for (uint256 i; i < body.length; ++i) {
            body[i] = raw[i + 1];
        }
        (bool[] memory oks, bytes[] memory outs, uint256[] memory gasUsed, uint256 blockNumber, uint256 timestamp) =
            abi.decode(body, (bool[], bytes[], uint256[], uint256, uint256));

        string memory json = string.concat(
            "{\n",
            '  "description": "HyperCore read precompile I/O recorded from HyperEVM mainnet. All calls ran in ONE eth_call (test/conformance/ConsistencyProbe.sol), so they reflect the same HyperCore block. gasUsed includes the CALL overhead measured inside the probe. Failed calls were given a 250000 gas cap.",\n',
            '  "chainId": 999,\n',
            '  "rpc": "https://rpc.hyperliquid.xyz/evm",\n',
            '  "evmBlockNumber": ',
            vm.toString(blockNumber),
            ",\n",
            '  "evmTimestamp": ',
            vm.toString(timestamp),
            ",\n",
            '  "l1BlockNumber": ',
            vm.toString(abi.decode(outs[0], (uint256))),
            ",\n",
            '  "recordedWith": "FOUNDRY_PROFILE=record RECORD_VECTORS=1 forge test --fork-url https://rpc.hyperliquid.xyz/evm --match-contract RecordVectors",\n',
            '  "calls": [\n'
        );
        for (uint256 i; i < c.length; ++i) {
            json = string.concat(json, _entry(c[i], oks[i], outs[i], gasUsed[i]), i + 1 < c.length ? ",\n" : "\n");
        }
        json = string.concat(json, "  ]\n}\n");
        vm.writeFile("test/conformance/vectors/hyperevm-mainnet.json", json);
    }

    function _entry(Call memory c, bool ok, bytes memory out, uint256 gasUsed) internal pure returns (string memory s) {
        s = string.concat(
            '    {"name": "',
            c.name,
            '", "precompile": "',
            vm.toString(c.target),
            '", "input": "',
            vm.toString(c.input),
            '", "ok": ',
            ok ? "true" : "false",
            ', "output": "',
            vm.toString(out),
            '", "gasUsed": ',
            vm.toString(gasUsed)
        );
        if (c.kind != 0 && ok) {
            uint256 rawValue = abi.decode(out, (uint256));
            uint8 decimals = c.kind == 1 ? 6 - c.szDecimals : 8 - c.szDecimals;
            s = string.concat(
                s,
                ', "raw": ',
                vm.toString(rawValue),
                ', "szDecimals": ',
                vm.toString(c.szDecimals),
                ', "priceDecimals": ',
                vm.toString(decimals),
                ', "price": "',
                _fmt(rawValue, decimals),
                '"'
            );
        }
        s = string.concat(s, "}");
    }

    /// @dev raw / 10^decimals as a decimal string.
    function _fmt(uint256 raw, uint8 decimals) internal pure returns (string memory) {
        uint256 unit = 10 ** decimals;
        string memory frac = vm.toString(raw % unit);
        while (bytes(frac).length < decimals) {
            frac = string.concat("0", frac);
        }
        return decimals == 0 ? vm.toString(raw) : string.concat(vm.toString(raw / unit), ".", frac);
    }
}
