// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDrop} from "../src/TimeLockMerkleDrop.sol";
import {TimeLockMerkleDropH19} from "../src/TimeLockMerkleDropH19.sol";
import {DeployTimeLockMerkleDropH19} from "../script/DeployTimeLockMerkleDropH19.s.sol";

/// @dev Same logic and timings as H19 but with a tree whose leaves the tests know.
contract DropHarness is TimeLockMerkleDrop {
    constructor(address owner_, bytes32 root_) TimeLockMerkleDrop(owner_, 19, 1798718400, 1798804800, root_) {}

    function symbol() public pure override returns (string memory) {
        return "TLMD19";
    }
}

/// @dev Owner that tries to re-enter sweepAfterExpiry from its receive hook.
contract ReentrantOwner {
    TimeLockMerkleDrop public drop;
    uint256 public attempts;

    function setDrop(TimeLockMerkleDrop d) external {
        drop = d;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        attempts++;
        drop.sweepAfterExpiry(payable(address(this)));
    }
}

contract RejectingReceiver {
    receive() external payable {
        revert("no");
    }
}

contract TimeLockMerkleDropH19Test is Test {
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    uint256 constant UNLOCK = 1798718400;
    uint256 constant EXPIRES = 1798804800;
    bytes32 constant ROOT = 0xcad2bce2dc22c75f0f2826b5ef74bf889235bd0dc80ffcb5a6d47b265bc85bd9;
    address constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH19 drop;
    DropHarness harness;
    bytes32[4] leaves;
    bytes32 treeRoot;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function setUp() public {
        vm.warp(1_766_000_000); // a time before the window, like Sepolia at deploy
        drop = new TimeLockMerkleDropH19();
        for (uint256 i; i < 4; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(i, address(uint160(0x1000 + i))))));
        }
        treeRoot = _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
        harness = new DropHarness(OWNER, treeRoot);
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = leaves[i ^ 1];
        p[1] = i < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
    }

    function _empty() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    // ---------- constants and views ----------

    function test_constantsAndViews() public view {
        assertEq(drop.DROP_HOUR(), 19);
        assertEq(drop.UNLOCK_AT(), UNLOCK);
        assertEq(drop.EXPIRES_AT(), EXPIRES);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86400);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.symbol(), "TLMD19");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertFalse(drop.isWindowOpen());
        assertFalse(drop.isClaimed(0));
        (address c, bytes32 l, uint64 t) = drop.claimRecord(0);
        assertEq(c, address(0));
        assertEq(l, bytes32(0));
        assertEq(t, 0);
    }

    function testFuzz_constructorNeverRevertsOnTimestamp(uint256 ts) public {
        vm.warp(ts);
        TimeLockMerkleDropH19 d = new TimeLockMerkleDropH19();
        assertEq(d.owner(), OWNER);
    }

    function test_deployScriptDeploys() public {
        DeployTimeLockMerkleDropH19 s = new DeployTimeLockMerkleDropH19();
        TimeLockMerkleDropH19 d = s.deploy();
        assertEq(d.owner(), OWNER);
        assertEq(d.MERKLE_ROOT(), ROOT);
    }

    function test_isWindowOpenBoundaries() public {
        vm.warp(UNLOCK - 1);
        assertFalse(drop.isWindowOpen());
        vm.warp(UNLOCK);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES - 1);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES);
        assertFalse(drop.isWindowOpen());
    }

    function testFuzz_isWindowOpen(uint256 ts) public {
        vm.warp(ts);
        assertEq(drop.isWindowOpen(), ts >= UNLOCK && ts < EXPIRES);
    }

    function test_verifyLeaf() public view {
        for (uint256 i; i < 4; ++i) {
            assertTrue(harness.verifyLeaf(leaves[i], _proof(i)));
            assertFalse(harness.verifyLeaf(leaves[i], _proof(i ^ 1)));
        }
        assertFalse(drop.verifyLeaf(leaves[0], _proof(0)));
    }

    // ---------- claim timing ----------

    function test_claimRevertsAtUnlockMinusOne() public {
        vm.warp(UNLOCK - 1);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDrop.NotYetUnlocked.selector);
        harness.claim(0, leaves[0], _proof(0));
        // same on the deployed H19 contract, even with a proof that would verify (leaf == root)
        vm.expectRevert(TimeLockMerkleDrop.NotYetUnlocked.selector);
        drop.claim(0, ROOT, _empty());
    }

    function test_claimAtUnlock() public {
        vm.warp(UNLOCK);
        vm.expectEmit(true, true, true, true, address(harness));
        emit DropClaimed(19, 0, alice, leaves[0], uint64(UNLOCK));
        vm.prank(alice);
        harness.claim(0, leaves[0], _proof(0));
        assertTrue(harness.isClaimed(0));
        assertFalse(harness.isClaimed(1));
        (address c, bytes32 l, uint64 t) = harness.claimRecord(0);
        assertEq(c, alice);
        assertEq(l, leaves[0]);
        assertEq(t, uint64(UNLOCK));
    }

    function test_claimAtExpiresMinusOne() public {
        vm.warp(EXPIRES - 1);
        vm.prank(bob);
        harness.claim(3, leaves[3], _proof(3));
        (address c,, uint64 t) = harness.claimRecord(3);
        assertEq(c, bob);
        assertEq(t, uint64(EXPIRES - 1));
    }

    function test_claimRevertsAtExpires() public {
        vm.warp(EXPIRES);
        vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
        harness.claim(0, leaves[0], _proof(0));
        vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
        drop.claim(0, ROOT, _empty());
    }

    function test_deployedH19ClaimPathAtBoundaries() public {
        // With an empty proof, MerkleProof.verify accepts leaf == root; it exercises the real contract's path.
        vm.warp(UNLOCK);
        vm.prank(alice);
        drop.claim(7, ROOT, _empty());
        assertTrue(drop.isClaimed(7));
        vm.warp(EXPIRES - 1);
        vm.prank(bob);
        drop.claim(300, ROOT, _empty());
        (address c,, uint64 t) = drop.claimRecord(300);
        assertEq(c, bob);
        assertEq(t, uint64(EXPIRES - 1));
        vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
        drop.claim(7, ROOT, _empty());
    }

    // ---------- claim failures ----------

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK + 100);
        vm.prank(alice);
        harness.claim(1, leaves[1], _proof(1));
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
        harness.claim(1, leaves[1], _proof(1));
        (address c,,) = harness.claimRecord(1);
        assertEq(c, alice);
    }

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        harness.claim(0, leaves[0], _proof(1));
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        harness.claim(0, keccak256("not a leaf"), _proof(0));
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        drop.claim(0, leaves[0], _proof(0));
        assertFalse(harness.isClaimed(0));
    }

    function test_revertOrderTimeBeforeClaimedBeforeProof() public {
        vm.warp(UNLOCK);
        harness.claim(2, leaves[2], _proof(2));
        // claimed index with a bad proof reports AlreadyClaimed
        vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
        harness.claim(2, bytes32(0), _empty());
        vm.warp(EXPIRES);
        vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
        harness.claim(2, bytes32(0), _empty());
    }

    function testFuzz_claimTiming(uint256 ts, uint256 index) public {
        index = bound(index, 0, 3);
        vm.warp(ts);
        if (ts < UNLOCK) {
            vm.expectRevert(TimeLockMerkleDrop.NotYetUnlocked.selector);
        } else if (ts >= EXPIRES) {
            vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
        }
        vm.prank(alice);
        harness.claim(index, leaves[index], _proof(index));
        bool open = ts >= UNLOCK && ts < EXPIRES;
        assertEq(harness.isClaimed(index), open);
        (,, uint64 t) = harness.claimRecord(index);
        assertEq(t, open ? uint64(ts) : 0);
    }

    function testFuzz_bitmapIsolation(uint256 a, uint256 b) public {
        vm.assume(a != b);
        vm.warp(UNLOCK);
        drop.claim(a, ROOT, _empty());
        assertTrue(drop.isClaimed(a));
        assertFalse(drop.isClaimed(b));
        vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
        drop.claim(a, ROOT, _empty());
        drop.claim(b, ROOT, _empty());
        assertTrue(drop.isClaimed(b));
    }

    function testFuzz_randomProofRejected(bytes32 leaf, bytes32 sibling) public {
        vm.assume(leaf != treeRoot);
        vm.warp(UNLOCK);
        bytes32[] memory p = new bytes32[](1);
        p[0] = sibling;
        vm.assume(_hashPair(leaf, sibling) != treeRoot);
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        harness.claim(0, leaf, p);
    }

    // ---------- sweepAfterExpiry ----------

    function test_receiveAcceptsEth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepRevertsBeforeExpiry() public {
        vm.deal(address(drop), 2 ether);
        uint256[3] memory times = [UNLOCK - 1, UNLOCK, EXPIRES - 1];
        for (uint256 i; i < 3; ++i) {
            vm.warp(times[i]);
            vm.prank(OWNER);
            vm.expectRevert(TimeLockMerkleDrop.NotYetExpired.selector);
            drop.sweepAfterExpiry(payable(OWNER));
        }
        assertEq(address(drop).balance, 2 ether);
    }

    function test_sweepOnlyOwner() public {
        vm.deal(address(drop), 2 ether);
        vm.warp(EXPIRES);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.sweepAfterExpiry(payable(alice));
        // the deployer (factory) has no power
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(address(drop).balance, 2 ether);
    }

    function test_sweepAtExpiry() public {
        vm.deal(address(drop), 2 ether);
        vm.warp(EXPIRES);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepZeroRecipientAndFailingRecipient() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES + 1);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDrop.ZeroRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        RejectingReceiver r = new RejectingReceiver();
        vm.expectRevert(TimeLockMerkleDrop.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(r)));
        vm.stopPrank();
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepReentrancyBlocked() public {
        ReentrantOwner attacker = new ReentrantOwner();
        DropHarness h = new DropHarness(address(attacker), treeRoot);
        attacker.setDrop(h);
        vm.deal(address(h), 1 ether);
        vm.warp(EXPIRES);
        vm.expectRevert(TimeLockMerkleDrop.SweepFailed.selector);
        attacker.sweep();
        assertEq(address(h).balance, 1 ether);
        assertEq(address(attacker).balance, 0);
    }

    function testFuzz_sweepGating(uint256 ts, uint96 amount) public {
        vm.deal(address(drop), amount);
        vm.warp(ts);
        vm.prank(OWNER);
        if (ts < EXPIRES) vm.expectRevert(TimeLockMerkleDrop.NotYetExpired.selector);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, ts < EXPIRES ? 0 : amount);
        assertEq(address(drop).balance + bob.balance, amount);
    }
}
