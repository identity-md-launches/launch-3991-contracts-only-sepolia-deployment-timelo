// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title TimeLockMerkleDrop
/// @notice Non-token, time-locked Merkle claim vault. A claim records who claimed which index and when.
/// @dev Abstract so that the deployed hour contract bakes in all its values and tests can use a known tree.
///      Non-pausable, non-upgradeable, mints nothing, charges nothing.
abstract contract TimeLockMerkleDrop is Ownable, ReentrancyGuard {
    struct ClaimRecord {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    uint8 public immutable DROP_HOUR;
    uint256 public immutable UNLOCK_AT;
    uint256 public immutable EXPIRES_AT;
    bytes32 public immutable MERKLE_ROOT;

    /// @dev Packed claim bitmap: bit (index % 256) of word (index / 256).
    mapping(uint256 => uint256) private _claimedBitMap;
    mapping(uint256 => ClaimRecord) private _records;
    /// @dev Leaves that have already been used for a claim: one claim per leaf, whatever the index.
    mapping(bytes32 => bool) private _leafClaimed;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);
    event Received(address indexed from, uint256 amount);

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotYetExpired();
    error ZeroRecipient();
    error SelfRecipient();
    error RenounceDisabled();
    error SweepFailed();

    /// @dev Never reads block.timestamp, so it cannot revert on the deploy time.
    constructor(address owner_, uint8 dropHour_, uint256 unlockAt_, uint256 expiresAt_, bytes32 root_) Ownable(owner_) {
        DROP_HOUR = dropHour_;
        UNLOCK_AT = unlockAt_;
        EXPIRES_AT = expiresAt_;
        MERKLE_ROOT = root_;
    }

    /// @notice Optional native ETH may be sent; it can only leave through sweepAfterExpiry.
    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    function symbol() public pure virtual returns (string memory);

    /// @notice No token exists; always 0.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        uint256 word = _claimedBitMap[index / 256];
        uint256 mask = uint256(1) << (index % 256);
        return word & mask == mask;
    }

    /// @notice True once `leaf` has been used for a claim, under any index.
    function isLeafClaimed(bytes32 leaf) external view returns (bool) {
        return _leafClaimed[leaf];
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage r = _records[index];
        return (r.claimant, r.leaf, r.claimedAt);
    }

    /// @notice The plain Merkle check, exactly OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`.
    /// @dev `claim` is stricter: it also refuses an empty proof (the only case where this returns true for
    ///      `leaf == MERKLE_ROOT`) and a leaf that was already used.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public view returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice Claims `index` for msg.sender during [UNLOCK_AT, EXPIRES_AT).
    /// @dev An index can be claimed once and a leaf can be used once. An empty proof is never valid: with one,
    ///      MerkleProof.verify only compares `leaf` with the public MERKLE_ROOT, which proves no membership.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index) || _leafClaimed[leaf]) revert AlreadyClaimed();
        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        _claimedBitMap[index / 256] |= uint256(1) << (index % 256);
        _leafClaimed[leaf] = true;
        uint64 claimedAt = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, leaf: leaf, claimedAt: claimedAt});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Disabled. Without an owner nobody could sweep, and ETH sent to receive() would be locked for good.
    /// @dev Strangers still get OwnableUnauthorizedAccount; the owner gets RenounceDisabled.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    /// @notice Owner-only: send the whole native ETH balance to `to`, only once the window has expired.
    function sweepAfterExpiry(address payable to) external nonReentrant onlyOwner {
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0)) revert ZeroRecipient();
        // The drop's own receive() would take the ETH back: Swept would be logged and nothing would leave.
        if (to == address(this)) revert SelfRecipient();
        uint256 amount = address(this).balance;
        emit Swept(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}
