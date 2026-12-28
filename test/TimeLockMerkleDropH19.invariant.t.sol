// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDrop} from "../src/TimeLockMerkleDrop.sol";
import {TimeLockMerkleDropH19} from "../src/TimeLockMerkleDropH19.sol";
import {DropFixture} from "./DropFixture.sol";

/// @notice Drives the drop with several callers, honest and broken claims, deposits, forced ETH, sweeps, ownership
///         transfers and a clock that only moves forward.
/// @dev What each call should do is worked out from the handler's own books, never from the drop's views. A wrong
///      outcome is written to `violation`, because a revert inside a handler would be discarded by the runner.
contract DropHandler is DropFixture {
    struct Book {
        bool claimed;
        address claimant;
        uint256 at;
        uint256 leafId;
    }

    TimeLockMerkleDropH19 public immutable drop;
    bytes32[] private leaves;
    bytes32[][] private proofs;

    uint256 public time;
    address public owner = OWNER;
    uint256 public ethIn;
    uint256 public ethOut;
    uint256 public claims;
    uint256 public refusedClaims;
    uint256 public sweeps;
    uint256 public refusedSweeps;
    string public violation;
    /// @dev Whether the last action wrote to the drop's storage, even if the write was then reverted.
    bool public dropWritten;
    mapping(uint256 => Book) public books;
    mapping(uint256 => bool) public leafUsed;

    constructor(TimeLockMerkleDropH19 drop_) {
        drop = drop_;
        leaves = _leaves();
        for (uint256 i; i < LEAVES; ++i) {
            proofs.push(_proofOf(leaves, i));
        }
        time = UNLOCK - 2 hours;
    }

    /// @dev The clock is kept here and set again on every call, so it does not rest on how the runner treats warps.
    modifier clocked() {
        vm.warp(time);
        vm.record();
        _;
        (, bytes32[] memory writes) = vm.accesses(address(drop));
        dropWritten = writes.length != 0;
    }

    function allBooks() external view returns (Book[LEAVES] memory all, bool[LEAVES] memory used) {
        for (uint256 i; i < LEAVES; ++i) {
            all[i] = books[i];
            used[i] = leafUsed[i];
        }
    }

    function actor(uint256 seed) public pure returns (address) {
        return seed % 5 == 0 ? OWNER : _account(seed % 5);
    }

    function recipient(uint256 seed) public pure returns (address payable) {
        return payable(address(uint160(0x5AFE0000 + seed % 3)));
    }

    function _broken(string memory what) private {
        if (bytes(violation).length == 0) violation = what;
    }

    // ---------- time ----------

    function wait_(uint256 seconds_) external {
        time += bound(seconds_, 0, 40 minutes);
    }

    /// @dev The fuzzer favours edge values, so `seed % n` is mostly 0. Choices are drawn from a hash instead, or most
    ///      sequences would jump past the window or break their proofs, and end with hardly a claim made.
    function _mix(uint256 seed) private view returns (uint256) {
        return uint256(keccak256(abi.encode(seed, claims, refusedClaims, time)));
    }

    function maybeWaitForEdge(uint256 seed) external {
        if (_mix(seed) % 16 == 0) waitForEdge();
    }

    /// @dev Jump to the next second at which the rules change.
    function waitForEdge() public {
        uint256[4] memory edges = [UNLOCK - 1, UNLOCK, EXPIRES - 1, EXPIRES];
        for (uint256 i; i < 4; ++i) {
            if (edges[i] > time) {
                time = edges[i];
                return;
            }
        }
    }

    // ---------- claims ----------

    function claimAtRandom(uint256 seed) external {
        uint256 x = _mix(seed);
        claim(x % 5, (x >> 32) % LEAVES, (x >> 64) % (2 * LEAVES), x >> 96);
    }

    /// @dev The leaf need not be the one meant for the index, so random sequences also replay a used leaf under a free
    ///      index and offer a fresh leaf for a taken one. `mode`: 0 breaks one bit of the proof, 1 offers the public
    ///      root with an empty proof, anything else is honest.
    function claim(uint256 who, uint256 which, uint256 leafSeed, uint256 breakSeed) public clocked {
        uint256 i = which % LEAVES;
        uint256 l = leafSeed % 2 == 0 ? i : (leafSeed / 2) % LEAVES;
        uint256 mode = breakSeed % 8;
        bytes32 leaf = leaves[l];
        bytes32[] memory proof = proofs[l];
        if (mode == 0) {
            proof[(breakSeed / 8) % proof.length] ^= bytes32(uint256(1) << ((breakSeed / 32) % 256));
        } else if (mode == 1) {
            leaf = drop.MERKLE_ROOT();
            proof = new bytes32[](0);
        }

        bytes4 expected;
        if (time < UNLOCK) expected = TimeLockMerkleDrop.NotYetUnlocked.selector;
        else if (time >= EXPIRES) expected = TimeLockMerkleDrop.DropExpired.selector;
        else if (books[i].claimed) expected = TimeLockMerkleDrop.AlreadyClaimed.selector;
        else if (mode != 1 && leafUsed[l]) expected = TimeLockMerkleDrop.AlreadyClaimed.selector;
        else if (mode < 2) expected = TimeLockMerkleDrop.InvalidProof.selector;

        vm.prank(actor(who));
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(drop.claim, (_index(i), leaf, proof)));

        if (ok) {
            if (expected != 0) _broken("a claim succeeded that had to fail");
            books[i] = Book(true, actor(who), time, l);
            leafUsed[l] = true;
            ++claims;
        } else {
            if (expected == 0) _broken("an honest first claim inside the window failed");
            else if (_selector(out) != expected) _broken("a claim failed with the wrong error");
            ++refusedClaims;
        }
    }

    // ---------- ETH ----------

    function deposit(uint256 who, uint256 amount) external clocked {
        amount = bound(amount, 0, 100 ether);
        vm.deal(actor(who), amount);
        vm.prank(actor(who));
        (bool ok,) = address(drop).call{value: amount}("");
        if (!ok) _broken("a deposit was refused");
        ethIn += amount;
    }

    /// @dev ETH that arrives without a call, as from a block reward or a self-destruct.
    function force(uint256 amount) external clocked {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(drop), address(drop).balance + amount);
        ethIn += amount;
    }

    function sweep(uint256 who, uint256 to) external clocked {
        // Half the calls come from the owner, or most of them would only test access control.
        address caller = who % 2 == 0 ? owner : actor(who / 2);
        uint256 held = ethIn - ethOut;
        uint256 before = recipient(to).balance;
        vm.prank(caller);
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (recipient(to))));
        uint256 paid = recipient(to).balance - before;
        ethOut += paid;
        if (ok) {
            if (caller != owner) _broken("somebody else swept");
            if (time < EXPIRES) _broken("swept before expiry");
            if (paid != held) _broken("a sweep did not pay the whole balance");
            ++sweeps;
        } else {
            if (paid != 0) _broken("a failed sweep paid");
            if (caller == owner && time >= EXPIRES) _broken("the owner could not sweep after expiry");
            bytes4 expected = caller != owner
                ? Ownable.OwnableUnauthorizedAccount.selector
                : TimeLockMerkleDrop.NotYetExpired.selector;
            if (_selector(out) != expected) _broken("a sweep failed with the wrong error");
            ++refusedSweeps;
        }
    }

    /// @dev Recipients the sweep must refuse: nobody, and the drop itself, which would only log a sweep.
    function sweepNowhere(uint256 who, bool toItself) external clocked {
        address caller = who % 2 == 0 ? owner : actor(who / 2);
        address payable to = payable(toItself ? address(drop) : address(0));
        vm.prank(caller);
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (to)));
        bytes4 expected =
            toItself ? TimeLockMerkleDrop.SelfRecipient.selector : TimeLockMerkleDrop.ZeroRecipient.selector;
        if (caller != owner) expected = Ownable.OwnableUnauthorizedAccount.selector;
        else if (time < EXPIRES) expected = TimeLockMerkleDrop.NotYetExpired.selector;
        if (ok) _broken("a sweep to nowhere succeeded");
        else if (_selector(out) != expected) _broken("a sweep to nowhere failed with the wrong error");
    }

    function renounceOwnership(uint256 who) external clocked {
        address caller = who % 2 == 0 ? owner : actor(who / 2);
        vm.prank(caller);
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(drop.renounceOwnership, ()));
        bytes4 expected = caller == owner
            ? TimeLockMerkleDrop.RenounceDisabled.selector
            : Ownable.OwnableUnauthorizedAccount.selector;
        if (ok) _broken("ownership was renounced");
        else if (_selector(out) != expected) _broken("renouncing failed with the wrong error");
    }

    function transferOwnership(uint256 who, uint256 to) external clocked {
        address caller = who % 2 == 0 ? owner : actor(who / 2);
        vm.prank(caller);
        (bool ok,) = address(drop).call(abi.encodeCall(drop.transferOwnership, (actor(to))));
        if (ok != (caller == owner)) _broken("ownership moved by, or refused to, the wrong caller");
        if (ok) owner = actor(to);
    }
}

contract TimeLockMerkleDropH19InvariantTest is DropFixture {
    DropHandler private handler;
    TimeLockMerkleDropH19 private drop;
    bytes32[] private leaves;

    function setUp() public {
        vm.warp(UNLOCK - 2 hours);
        leaves = _leaves();
        drop = _deployWithRoot(_rootOf(leaves));
        handler = new DropHandler(drop);
        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = handler.wait_.selector;
        selectors[1] = handler.maybeWaitForEdge.selector;
        selectors[2] = handler.claimAtRandom.selector;
        selectors[3] = handler.deposit.selector;
        selectors[4] = handler.force.selector;
        selectors[5] = handler.sweep.selector;
        selectors[6] = handler.transferOwnership.selector;
        selectors[7] = handler.sweepNowhere.selector;
        selectors[8] = handler.renounceOwnership.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function _checkEth() private view {
        assertEq(address(drop).balance, handler.ethIn() - handler.ethOut(), "ETH went missing");
        uint256 received;
        for (uint256 i; i < 3; ++i) {
            received += handler.recipient(i).balance;
        }
        assertEq(received, handler.ethOut(), "ETH left for somewhere else");
        if (handler.time() < EXPIRES) assertEq(handler.ethOut(), 0, "ETH left before expiry");
    }

    function _checkRecords() private view {
        uint256 claimed;
        uint256 used;
        (DropHandler.Book[LEAVES] memory books, bool[LEAVES] memory leafUsed) = handler.allBooks();
        for (uint256 i; i < LEAVES; ++i) {
            bool done = books[i].claimed;
            assertEq(drop.isClaimed(_index(i)), done, "bitmap disagrees with the claims made");
            (address who, bytes32 leaf, uint64 when) = drop.claimRecord(_index(i));
            assertEq(who, books[i].claimant, "claimant changed");
            assertEq(leaf, done ? leaves[books[i].leafId] : bytes32(0), "leaf changed");
            assertEq(when, books[i].at, "claim time changed");
            if (done) {
                assertTrue(when >= UNLOCK && when < EXPIRES, "claimed outside the window");
                ++claimed;
            }
            assertEq(drop.isLeafClaimed(leaves[i]), leafUsed[i], "a leaf's use is misreported");
            if (leafUsed[i]) ++used;
        }
        assertEq(used, claimed, "a leaf was used for more than one index");
        assertFalse(drop.isLeafClaimed(drop.MERKLE_ROOT()), "the public root was used as a leaf");
        assertEq(claimed, handler.claims(), "claims counted twice");
        assertFalse(drop.isClaimed(2), "a neighbouring bit was set");
        assertFalse(drop.isClaimed(254), "a neighbouring bit was set");
        assertFalse(drop.isClaimed(258), "a neighbouring bit was set");
    }

    function _checkTerms() private view {
        assertEq(drop.DROP_HOUR(), 19);
        assertEq(drop.UNLOCK_AT(), UNLOCK);
        assertEq(drop.EXPIRES_AT(), EXPIRES);
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD19");
        assertEq(drop.owner(), handler.owner(), "ownership moved without a transfer");
    }

    /// @dev One campaign checks every property after every call. The records are read back only after an action that
    ///      wrote to the drop's storage: their views depend on nothing else, and reading them is most of the cost.
    /// forge-config: default.invariant.runs = 256
    function invariant_everyCallAndAllBooksAndTermsHold() public view {
        assertEq(handler.violation(), "");
        _checkEth();
        if (handler.dropWritten()) _checkRecords();
        _checkTerms();
    }

    /// @dev At the end of every sequence, whatever the last action was.
    function afterInvariant() public view {
        _checkRecords();
    }

    /// @dev Walks the handler through a whole life, so the invariants above are known not to be vacuous.
    function test_handlerReachesEveryOutcome() public {
        handler.deposit(1, 5 ether);
        handler.claim(1, 0, 0, 2); // too early
        handler.sweep(0, 0); // owner, too early
        handler.sweepNowhere(0, true); // too early comes first
        handler.waitForEdge();
        assertEq(handler.time(), UNLOCK - 1);
        handler.claim(1, 0, 0, 2); // still too early
        assertEq(handler.claims(), 0);
        handler.waitForEdge();
        assertEq(handler.time(), UNLOCK);
        handler.claim(1, 0, 0, 0); // broken proof
        handler.claim(1, 0, 0, 1); // the public root with an empty proof
        assertEq(handler.claims(), 0);
        handler.claim(1, 0, 0, 2);
        handler.claim(2, 0, 0, 2); // duplicate
        handler.claim(2, 0, 3, 2); // a fresh leaf for a taken index
        assertFalse(handler.leafUsed(1));
        handler.claim(2, 1, 1, 2); // a used leaf for a free index
        assertEq(handler.claims(), 1);
        handler.waitForEdge();
        assertEq(handler.time(), EXPIRES - 1);
        handler.claim(2, 7, 13, 2); // leaf 6 under the index meant for leaf 7
        assertEq(handler.claims(), 2);
        handler.sweep(0, 1); // owner, one second early
        assertEq(handler.sweeps(), 0);
        _checkEth();
        handler.waitForEdge();
        assertEq(handler.time(), EXPIRES);
        handler.claim(3, 3, 0, 2); // too late
        handler.transferOwnership(0, 2);
        handler.renounceOwnership(0);
        handler.renounceOwnership(3);
        handler.force(7);
        handler.sweepNowhere(0, true);
        handler.sweepNowhere(0, false);
        handler.sweepNowhere(3, false);
        handler.sweep(3, 1); // not the owner
        assertEq(handler.sweeps(), 0);
        handler.sweep(0, 1);
        assertEq(handler.sweeps(), 1);
        assertEq(handler.claims(), 2);
        assertEq(handler.refusedClaims(), 8);
        assertEq(handler.refusedSweeps(), 3);
        assertEq(handler.ethOut(), 5 ether + 7);
        assertEq(handler.violation(), "");
        _checkEth();
        _checkRecords();
        _checkTerms();
    }
}
