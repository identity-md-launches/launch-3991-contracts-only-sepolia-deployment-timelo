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
    }

    TimeLockMerkleDropH19 public immutable drop;
    bytes32[] private leaves;

    uint256 public time;
    address public owner = OWNER;
    uint256 public ethIn;
    uint256 public ethOut;
    uint256 public claims;
    uint256 public refusedClaims;
    uint256 public sweeps;
    uint256 public refusedSweeps;
    string public violation;
    mapping(uint256 => Book) public books;

    constructor(TimeLockMerkleDropH19 drop_) {
        drop = drop_;
        leaves = _leaves();
        time = UNLOCK - 2 hours;
    }

    /// @dev The clock is kept here and set again on every call, so it does not rest on how the runner treats warps.
    modifier clocked() {
        vm.warp(time);
        _;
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

    /// @dev Rarely, jump to the next second at which the rules change.
    function waitForEdge(uint256 seed) external {
        if (seed % 8 != 0) return;
        uint256[4] memory edges = [UNLOCK - 1, UNLOCK, EXPIRES - 1, EXPIRES];
        for (uint256 i; i < 4; ++i) {
            if (edges[i] > time) {
                time = edges[i];
                return;
            }
        }
    }

    // ---------- claims ----------

    function claim(uint256 who, uint256 which, uint256 breakSeed) external clocked {
        uint256 i = which % LEAVES;
        uint256 index = _index(i);
        bytes32[] memory proof = _proofOf(leaves, i);
        bool honest = breakSeed % 4 != 0;
        if (!honest) proof[(breakSeed / 4) % proof.length] ^= bytes32(uint256(1) << ((breakSeed / 16) % 256));

        bytes4 expected;
        if (time < UNLOCK) expected = TimeLockMerkleDrop.NotYetUnlocked.selector;
        else if (time >= EXPIRES) expected = TimeLockMerkleDrop.DropExpired.selector;
        else if (books[i].claimed) expected = TimeLockMerkleDrop.AlreadyClaimed.selector;
        else if (!honest) expected = TimeLockMerkleDrop.InvalidProof.selector;

        vm.prank(actor(who));
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(drop.claim, (index, leaves[i], proof)));

        if (ok) {
            if (expected != 0) _broken("a claim succeeded that had to fail");
            if (books[i].claimed) _broken("an index was claimed twice");
            books[i] = Book(true, actor(who), time);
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

    function setUp() public {
        vm.warp(UNLOCK - 2 hours);
        drop = _deployWithRoot(_rootOf(_leaves()));
        handler = new DropHandler(drop);
        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = handler.wait_.selector;
        selectors[1] = handler.waitForEdge.selector;
        selectors[2] = handler.claim.selector;
        selectors[3] = handler.deposit.selector;
        selectors[4] = handler.force.selector;
        selectors[5] = handler.sweep.selector;
        selectors[6] = handler.transferOwnership.selector;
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
        bytes32[] memory leaves = _leaves();
        uint256 claimed;
        for (uint256 i; i < LEAVES; ++i) {
            (bool done, address claimant, uint256 at) = handler.books(i);
            assertEq(drop.isClaimed(_index(i)), done, "bitmap disagrees with the claims made");
            (address who, bytes32 leaf, uint64 when) = drop.claimRecord(_index(i));
            assertEq(who, claimant, "claimant changed");
            assertEq(leaf, done ? leaves[i] : bytes32(0), "leaf changed");
            assertEq(when, at, "claim time changed");
            if (done) {
                assertTrue(when >= UNLOCK && when < EXPIRES, "claimed outside the window");
                ++claimed;
            }
        }
        assertEq(claimed, handler.claims(), "claims counted twice");
        assertFalse(drop.isClaimed(2), "a neighbouring bit was set");
        assertFalse(drop.isClaimed(254), "a neighbouring bit was set");
        assertFalse(drop.isClaimed(258), "a neighbouring bit was set");
    }

    /// forge-config: default.invariant.runs = 256
    function invariant_everyCallDoesWhatTheBriefSays() public view {
        assertEq(handler.violation(), "");
    }

    /// forge-config: default.invariant.runs = 256
    function invariant_ethInEqualsEthHeldPlusEthSwept() public view {
        _checkEth();
    }

    /// forge-config: default.invariant.runs = 256
    function invariant_eachIndexIsClaimedOnceAndItsRecordNeverChanges() public view {
        _checkRecords();
    }

    /// forge-config: default.invariant.runs = 64
    function invariant_termsNeverMove() public view {
        assertEq(drop.DROP_HOUR(), 19);
        assertEq(drop.UNLOCK_AT(), UNLOCK);
        assertEq(drop.EXPIRES_AT(), EXPIRES);
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD19");
        assertEq(drop.owner(), handler.owner());
    }

    /// @dev Walks the handler through a whole life, so the invariants above are known not to be vacuous.
    function test_handlerReachesEveryOutcome() public {
        handler.deposit(1, 5 ether);
        handler.claim(1, 0, 1); // too early
        handler.sweep(0, 0); // owner, too early
        handler.waitForEdge(0);
        assertEq(handler.time(), UNLOCK - 1);
        handler.claim(1, 0, 1); // still too early
        assertEq(handler.claims(), 0);
        handler.waitForEdge(0);
        assertEq(handler.time(), UNLOCK);
        handler.claim(1, 0, 4); // broken proof
        assertEq(handler.claims(), 0);
        handler.claim(1, 0, 1);
        handler.claim(2, 0, 1); // duplicate
        handler.waitForEdge(0);
        assertEq(handler.time(), EXPIRES - 1);
        handler.claim(2, 7, 1);
        assertEq(handler.claims(), 2);
        handler.sweep(0, 1); // owner, one second early
        assertEq(handler.sweeps(), 0);
        _checkEth();
        handler.waitForEdge(0);
        assertEq(handler.time(), EXPIRES);
        handler.claim(3, 3, 1); // too late
        handler.transferOwnership(0, 2);
        handler.force(7);
        handler.sweep(3, 1); // not the owner
        assertEq(handler.sweeps(), 0);
        handler.sweep(0, 1);
        assertEq(handler.sweeps(), 1);
        assertEq(handler.claims(), 2);
        assertEq(handler.refusedClaims(), 5);
        assertEq(handler.refusedSweeps(), 3);
        assertEq(handler.ethOut(), 5 ether + 7);
        assertEq(handler.violation(), "");
        _checkEth();
        _checkRecords();
    }
}
