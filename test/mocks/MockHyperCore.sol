// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";

/// @notice Stand-in for one HyperCore read precompile, etched (vm.etch) at the precompile's address. It follows
///         HyperEVM's calling convention: raw ABI input without a selector, raw ABI output, and on an invalid input
///         it fails consuming all forwarded gas (INVALID opcode). Each etched copy keeps its own storage.
///
///         - 0x809 (l1BlockNumber): returns `l1Base + block.number`, so it advances with vm.roll.
///         - scalar precompiles (0x806, 0x807, 0x808): return the value set for the index, fail if unset.
///         - any other: returns the bytes set for the index (a pre-encoded struct), fail if unset.
contract MockHyperCore {
    mapping(uint32 => uint64) public values;
    mapping(uint32 => bool) public known;
    mapping(uint32 => bytes) public blobs;
    uint64 public l1Base;

    function setValue(uint32 index, uint64 value) external {
        values[index] = value;
        known[index] = true;
    }

    function setBlob(uint32 index, bytes calldata blob) external {
        blobs[index] = blob;
    }

    function setL1Base(uint64 base) external {
        l1Base = base;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        if (address(this) == HC.L1_BLOCK_NUMBER) {
            if (input.length != 0) _fail();
            return abi.encode(l1Base + uint64(block.number));
        }
        if (input.length != 32) _fail();
        uint256 word = abi.decode(input, (uint256));
        if (word > type(uint32).max) _fail();
        uint32 index = uint32(word);
        if (blobs[index].length != 0) return blobs[index];
        if (!known[index]) _fail();
        return abi.encode(values[index]);
    }

    function _fail() private pure {
        assembly {
            invalid()
        }
    }
}

/// @notice Installs MockHyperCore at the precompile addresses used by the tests.
library MockHyperCoreInstaller {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function install() internal {
        bytes memory code = address(new MockHyperCore()).code;
        vm.etch(HC.MARK_PX, code);
        vm.etch(HC.ORACLE_PX, code);
        vm.etch(HC.SPOT_PX, code);
        vm.etch(HC.L1_BLOCK_NUMBER, code);
        vm.etch(HC.PERP_ASSET_INFO, code);
        vm.etch(HC.SPOT_INFO, code);
        vm.etch(HC.TOKEN_INFO, code);
        vm.etch(HC.BBO, code);
    }

    function mark(uint32 perp, uint64 v) internal {
        MockHyperCore(payable(HC.MARK_PX)).setValue(perp, v);
    }

    function oracle(uint32 perp, uint64 v) internal {
        MockHyperCore(payable(HC.ORACLE_PX)).setValue(perp, v);
    }

    function spot(uint32 index, uint64 v) internal {
        MockHyperCore(payable(HC.SPOT_PX)).setValue(index, v);
    }

    function l1Base(uint64 base) internal {
        MockHyperCore(payable(HC.L1_BLOCK_NUMBER)).setL1Base(base);
    }

    function blob(address precompile, uint32 index, bytes memory b) internal {
        MockHyperCore(payable(precompile)).setBlob(index, b);
    }
}
