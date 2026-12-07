// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {HyperCoreUnits} from "../../src/lib/HyperCoreUnits.sol";

/// @title GoldenVectors
/// @notice Offline checks of the golden vectors recorded from HyperEVM mainnet (vectors/hyperevm-mainnet.json):
///         the decoders and the decimal conventions in this repository reproduce the recorded outputs, and every
///         struct output is the canonical ABI encoding of its decoded value (decode then re-encode gives the same
///         bytes). An implementer can use the same file as byte-level expected I/O: the inputs are exact, the
///         metadata outputs (perpAssetInfo, spotInfo, tokenInfo) are stable, the prices are examples of the shape.
contract GoldenVectorsTest is Test {
    string internal json;

    function setUp() public {
        json = vm.readFile("test/conformance/vectors/hyperevm-mainnet.json");
    }

    function _key(uint256 i, string memory field) internal pure returns (string memory) {
        return string.concat(".calls[", vm.toString(i), "].", field);
    }

    function _index(string memory name) internal view returns (uint256) {
        for (uint256 i; i < 64; ++i) {
            if (keccak256(bytes(vm.parseJsonString(json, _key(i, "name")))) == keccak256(bytes(name))) return i;
        }
        revert(string.concat("vector not found: ", name));
    }

    function _output(string memory name) internal view returns (bytes memory) {
        return vm.parseJsonBytes(json, _key(_index(name), "output"));
    }

    function test_metadata() public view {
        assertEq(vm.parseJsonUint(json, ".chainId"), 999);
        assertGt(vm.parseJsonUint(json, ".evmBlockNumber"), 0);
        assertGt(vm.parseJsonUint(json, ".l1BlockNumber"), 0);
        // l1BlockNumber() output equals the top-level l1BlockNumber
        assertEq(abi.decode(_output("l1BlockNumber()"), (uint256)), vm.parseJsonUint(json, ".l1BlockNumber"));
    }

    /// Every scalar price decodes to the recorded raw value and, with the recorded szDecimals, to the recorded
    /// human-readable price (perp: raw / 10^(6 - szDecimals), spot: raw / 10^(8 - szDecimals)).
    function test_prices_decode_and_scale() public view {
        string[7] memory names =
            ["markPx(0)", "oraclePx(0)", "markPx(1)", "oraclePx(1)", "markPx(159)", "oraclePx(159)", "spotPx(107)"];
        for (uint256 k; k < names.length; ++k) {
            uint256 i = _index(names[k]);
            bytes memory out = vm.parseJsonBytes(json, _key(i, "output"));
            assertEq(out.length, 32);
            uint256 raw = abi.decode(out, (uint256));
            assertEq(raw, vm.parseJsonUint(json, _key(i, "raw")));
            uint8 sz = uint8(vm.parseJsonUint(json, _key(i, "szDecimals")));
            bool isSpot = k == 6;
            uint256 wad =
                isSpot ? HyperCoreUnits.spotPxToWad(uint64(raw), sz) : HyperCoreUnits.perpPxToWad(uint64(raw), sz);
            uint8 decimals = isSpot ? HyperCoreUnits.spotPxDecimals(sz) : HyperCoreUnits.perpPxDecimals(sz);
            assertEq(decimals, vm.parseJsonUint(json, _key(i, "priceDecimals")));
            // the recorded human price, parsed back as a wad, equals the library's conversion
            assertEq(vm.parseUint(_stripDot(vm.parseJsonString(json, _key(i, "price")))) * 10 ** (18 - decimals), wad);
        }
    }

    /// Mark and oracle of the same perp, and the perp and spot price of HYPE, agree within 1% (same units).
    function test_prices_are_mutually_consistent() public view {
        uint256 btcMark = HyperCoreUnits.perpPxToWad(uint64(abi.decode(_output("markPx(0)"), (uint256))), 5);
        uint256 btcOracle = HyperCoreUnits.perpPxToWad(uint64(abi.decode(_output("oraclePx(0)"), (uint256))), 5);
        uint256 hypePerp = HyperCoreUnits.perpPxToWad(uint64(abi.decode(_output("markPx(159)"), (uint256))), 2);
        uint256 hypeSpot = HyperCoreUnits.spotPxToWad(uint64(abi.decode(_output("spotPx(107)"), (uint256))), 2);
        assertApproxEqRel(btcMark, btcOracle, 0.01e18);
        assertApproxEqRel(hypePerp, hypeSpot, 0.01e18);
        HC.Bbo memory b = abi.decode(_output("bbo(0)"), (HC.Bbo));
        assertLe(b.bid, b.ask);
        assertApproxEqRel(HyperCoreUnits.perpPxToWad(b.bid, 5), btcMark, 0.01e18);
    }

    function test_perpAssetInfo_decodes_canonically() public view {
        bytes memory out = _output("perpAssetInfo(0)");
        HC.PerpAssetInfo memory btc = abi.decode(out, (HC.PerpAssetInfo));
        assertEq(btc.coin, "BTC");
        assertEq(btc.szDecimals, 5);
        assertEq(abi.encode(btc), out, "non-canonical encoding");

        out = _output("perpAssetInfo(1)");
        HC.PerpAssetInfo memory eth = abi.decode(out, (HC.PerpAssetInfo));
        assertEq(eth.coin, "ETH");
        assertEq(eth.szDecimals, 4);
        assertEq(abi.encode(eth), out);

        out = _output("perpAssetInfo(159)");
        HC.PerpAssetInfo memory hype = abi.decode(out, (HC.PerpAssetInfo));
        assertEq(hype.coin, "HYPE");
        assertEq(hype.szDecimals, 2);
        assertEq(abi.encode(hype), out);
    }

    function test_spotAndTokenInfo_decode_canonically() public view {
        bytes memory out = _output("spotInfo(107)");
        HC.SpotInfo memory s = abi.decode(out, (HC.SpotInfo));
        assertEq(s.tokens[0], 150);
        assertEq(s.tokens[1], 0);
        assertEq(abi.encode(s), out);

        out = _output("tokenInfo(150)");
        HC.TokenInfo memory t = abi.decode(out, (HC.TokenInfo));
        assertEq(t.name, "HYPE");
        assertEq(t.szDecimals, 2);
        assertEq(t.weiDecimals, 8);
        assertEq(abi.encode(t), out);
    }

    function test_failures_recorded() public view {
        uint256 i = _index("markPx(4000000000)");
        assertFalse(vm.parseJsonBool(json, _key(i, "ok")));
        // HyperEVM: a failing read consumes all the gas forwarded to it (the probe forwarded 250,000)
        assertGe(vm.parseJsonUint(json, _key(i, "gasUsed")), 250_000);
        i = _index("markPx(<empty input>)");
        assertFalse(vm.parseJsonBool(json, _key(i, "ok")));
    }

    function _stripDot(string memory s) internal pure returns (string memory) {
        bytes memory b = bytes(s);
        bytes memory out = new bytes(b.length);
        uint256 n;
        for (uint256 i; i < b.length; ++i) {
            if (b[i] != ".") out[n++] = b[i];
        }
        assembly {
            mstore(out, n)
        }
        return string(out);
    }
}
