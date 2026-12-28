// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH19} from "../src/TimeLockMerkleDropH19.sol";

/// @notice Shared set-up for the H19 suites.
/// @dev The leaves behind the production MERKLE_ROOT are not public, so no honest proof for it can be made here.
///      `_deployWithRoot` deploys the real TimeLockMerkleDropH19 and replaces only the 32 root bytes in its runtime.
///      Everything else under test, including the hour, times, owner and logic, is the production bytecode.
abstract contract DropFixture is Test {
    // Values from the brief, written out again on purpose: never read from the contract under test.
    uint256 internal constant UNLOCK = 1798718400;
    uint256 internal constant EXPIRES = 1798804800;
    bytes32 internal constant H19_ROOT = 0xcad2bce2dc22c75f0f2826b5ef74bf889235bd0dc80ffcb5a6d47b265bc85bd9;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 internal constant LEAVES = 8;

    /// @dev Indices on both sides of the bitmap's word boundary, and the largest one.
    function _index(uint256 i) internal pure returns (uint256) {
        uint256[LEAVES] memory all = [uint256(0), 1, 255, 256, 257, 511, uint256(1) << 255, type(uint256).max];
        return all[i];
    }

    function _account(uint256 i) internal pure returns (address) {
        return address(uint160(0xA11CE000 + i));
    }

    function _leaves() internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(_index(i), _account(i)))));
        }
    }

    /// @dev Next level of a sorted-pair tree; an odd node moves up unchanged.
    function _up(bytes32[] memory level) private pure returns (bytes32[] memory next) {
        next = new bytes32[]((level.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            if (2 * i + 1 == level.length) {
                next[i] = level[2 * i];
                continue;
            }
            (bytes32 a, bytes32 b) = (level[2 * i], level[2 * i + 1]);
            next[i] = a < b ? keccak256(bytes.concat(a, b)) : keccak256(bytes.concat(b, a));
        }
    }

    function _rootOf(bytes32[] memory level) internal pure returns (bytes32) {
        while (level.length > 1) level = _up(level);
        return level[0];
    }

    function _proofOf(bytes32[] memory level, uint256 i) internal pure returns (bytes32[] memory proof) {
        bytes32[] memory found = new bytes32[](32);
        uint256 n;
        while (level.length > 1) {
            uint256 sibling = i ^ 1;
            if (sibling < level.length) found[n++] = level[sibling];
            level = _up(level);
            i /= 2;
        }
        proof = new bytes32[](n);
        for (uint256 j; j < n; ++j) {
            proof[j] = found[j];
        }
    }

    function _deployWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH19 drop) {
        drop = new TimeLockMerkleDropH19();
        bytes memory code = address(drop).code;
        uint256 replaced;
        for (uint256 at = 32; at <= code.length; ++at) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(code, at))
            }
            if (word == H19_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(code, at), root)
                }
                ++replaced;
            }
        }
        require(replaced != 0, "fixture: production root not found in the runtime");
        vm.etch(address(drop), code);
        require(drop.MERKLE_ROOT() == root, "fixture: root not replaced");
    }

    function _selector(bytes memory data) internal pure returns (bytes4 s) {
        if (data.length >= 4) s = bytes4(data);
    }
}
