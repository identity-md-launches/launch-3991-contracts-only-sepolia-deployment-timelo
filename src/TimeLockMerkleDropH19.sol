// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDrop} from "./TimeLockMerkleDrop.sol";

/// @title TimeLockMerkleDropH19
/// @notice Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf, Hour 19 of 24:
///         "Hour 19 — Concord Crash: Three Voice-Led Chord Tones on the Edge".
/// @dev Zero constructor arguments; every value is a constant. Claim window is exactly 86400 seconds.
contract TimeLockMerkleDropH19 is TimeLockMerkleDrop {
    /// @notice Launch owner (the only role): may sweep native ETH after expiry.
    address public constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint8 public constant HOUR = 19;
    /// @notice 2026-12-31T12:00:00Z
    uint256 public constant UNLOCK_TIME = 1798718400;
    /// @notice 2027-01-01T12:00:00Z
    uint256 public constant EXPIRY_TIME = 1798804800;
    bytes32 public constant ROOT = 0xcad2bce2dc22c75f0f2826b5ef74bf889235bd0dc80ffcb5a6d47b265bc85bd9;
    string public constant TITLE = "Hour 19 \xe2\x80\x94 Concord Crash: Three Voice-Led Chord Tones on the Edge";

    constructor() TimeLockMerkleDrop(LAUNCH_OWNER, HOUR, UNLOCK_TIME, EXPIRY_TIME, ROOT) {}

    function symbol() public pure override returns (string memory) {
        return "TLMD19";
    }
}
