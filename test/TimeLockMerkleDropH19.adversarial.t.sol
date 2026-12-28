// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDrop} from "../src/TimeLockMerkleDrop.sol";
import {TimeLockMerkleDropH19} from "../src/TimeLockMerkleDropH19.sol";
import {DropFixture} from "./DropFixture.sol";
import {WalletGas} from "./WalletGas.sol";

/// @dev Stands in for the launch factory: CREATE2 from a contract.
contract Factory {
    function deploy(bytes memory code, bytes32 salt) external payable returns (address made) {
        uint256 value = msg.value;
        assembly ("memory-safe") {
            made := create2(value, add(code, 32), mload(code), salt)
        }
    }
}

/// @dev Owns the drop, receives the sweep, and tries to sweep again from its receive hook. It swallows the inner
///      failure, so the outer sweep completes and the test can see exactly what stopped the second one.
contract SwallowingReentrant {
    TimeLockMerkleDrop private immutable drop;
    bool public entered;
    bool public innerOk;
    bytes4 public innerError;

    constructor(TimeLockMerkleDrop drop_) {
        drop = drop_;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        if (entered) return;
        entered = true;
        bytes memory out;
        (innerOk, out) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (payable(address(this)))));
        if (out.length >= 4) innerError = bytes4(out);
    }
}

/// @dev A smart wallet whose receive hook does real work.
contract BusyReceiver {
    uint256[] public log;

    event Got(uint256 amount);

    receive() external payable {
        for (uint256 i; i < 10; ++i) {
            log.push(msg.value + i);
        }
        emit Got(msg.value);
    }
}

contract GasBurner {
    receive() external payable {
        assembly {
            invalid()
        }
    }
}

contract TimeLockMerkleDropH19AdversarialTest is DropFixture, WalletGas {
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    TimeLockMerkleDropH19 private drop;
    bytes32[] private leaves;
    address payable private safe = payable(makeAddr("safe"));
    address private stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(UNLOCK - 1 days);
        leaves = _leaves();
        drop = _deployWithRoot(_rootOf(leaves));
    }

    function _proof(uint256 i) private view returns (bytes32[] memory) {
        return _proofOf(leaves, i);
    }

    function _claim(uint256 i) private {
        bytes32[] memory p = _proof(i);
        vm.prank(_account(i));
        drop.claim(_index(i), leaves[i], p);
    }

    function _claimData(uint256 i) private view returns (bytes memory) {
        return abi.encodeCall(drop.claim, (_index(i), leaves[i], _proof(i)));
    }

    function _assertUntouched(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address who, bytes32 leaf, uint64 at) = drop.claimRecord(index);
        assertEq(who, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(at, 0);
    }

    // ---------- deployment ----------

    function test_deployThroughFactoryKeepsLaunchOwnerAndFitsCodeLimit() public {
        Factory factory = new Factory();
        address made = factory.deploy(type(TimeLockMerkleDropH19).creationCode, bytes32(uint256(1)));
        assertTrue(made != address(0));
        assertEq(TimeLockMerkleDropH19(payable(made)).owner(), OWNER);
        assertEq(TimeLockMerkleDropH19(payable(made)).MERKLE_ROOT(), H19_ROOT);
        assertLe(made.code.length, 24_576);
    }

    function test_constructorRefusesEth() public {
        Factory factory = new Factory();
        assertEq(factory.deploy{value: 1}(type(TimeLockMerkleDropH19).creationCode, 0), address(0));
    }

    function test_constructorAtTheEdgesOfTime() public {
        uint256[6] memory times = [uint256(0), UNLOCK - 1, UNLOCK, EXPIRES, uint256(1) << 64, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(new TimeLockMerkleDropH19().EXPIRES_AT(), EXPIRES);
        }
    }

    function test_noPauseMintTransferOrUpgradeEntryPoints() public {
        string[9] memory signatures = [
            "pause()",
            "unpause()",
            "mint(address,uint256)",
            "transfer(address,uint256)",
            "transferFrom(address,address,uint256)",
            "approve(address,uint256)",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "initialize()"
        ];
        vm.warp(EXPIRES);
        for (uint256 i; i < signatures.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(drop)
                .call(abi.encodePacked(bytes4(keccak256(bytes(signatures[i]))), abi.encode(OWNER, 0x40, 0, 0)));
            assertFalse(ok, signatures[i]);
        }
    }

    // ---------- claim: what succeeds ----------

    /// @dev The first and the last second of the window, on both sides of a bitmap word and at the largest index.
    function test_everyIndexClaimsOnceAndOnlyItself() public {
        for (uint256 i; i < LEAVES; ++i) {
            uint256 at = i % 2 == 0 ? UNLOCK : EXPIRES - 1;
            vm.warp(at);
            _assertUntouched(_index(i));

            vm.expectEmit(true, true, true, true, address(drop));
            emit DropClaimed(19, _index(i), _account(i), leaves[i], uint64(at));
            _claim(i);

            for (uint256 j; j < LEAVES; ++j) {
                assertEq(drop.isClaimed(_index(j)), j <= i);
            }
            (address who, bytes32 leaf, uint64 when) = drop.claimRecord(_index(i));
            assertEq(who, _account(i));
            assertEq(leaf, leaves[i]);
            assertEq(when, at);
        }
        // Neighbours of the claimed bits that nobody claimed.
        uint256[5] memory free = [uint256(2), 254, 258, 512, type(uint256).max - 1];
        for (uint256 i; i < free.length; ++i) {
            _assertUntouched(free[i]);
        }
    }

    function test_claimEmitsExactlyOneEventWithTheBriefedLayout() public {
        vm.warp(UNLOCK);
        vm.recordLogs();
        _claim(3);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 19);
        assertEq(uint256(logs[0].topics[2]), 256);
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(_account(3)))));
        assertEq(logs[0].data, abi.encode(leaves[3], uint64(UNLOCK)));
    }

    function test_claimantIsTheCallerNotTheTransactionOrigin() public {
        vm.warp(UNLOCK);
        bytes32[] memory p = _proof(0);
        address wallet = address(new BusyReceiver());
        vm.prank(wallet, stranger);
        drop.claim(0, leaves[0], p);
        (address who,,) = drop.claimRecord(0);
        assertEq(who, wallet);
    }

    /// @dev Packed: 0 and 255 share one storage slot more than 0 and 256 do.
    function test_bitmapPacks256IndicesIntoOneSlot() public {
        vm.warp(UNLOCK);
        bytes32[] memory at0 = _slotsWrittenByClaim(0);
        bytes32[] memory at255 = _slotsWrittenByClaim(2);
        bytes32[] memory at256 = _slotsWrittenByClaim(3);
        assertEq(_shared(at0, at255), _shared(at0, at256) + 1);
    }

    function _slotsWrittenByClaim(uint256 i) private returns (bytes32[] memory writes) {
        vm.record();
        _claim(i);
        (, writes) = vm.accesses(address(drop));
        assertGt(writes.length, 0);
    }

    function _shared(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 n) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) ++n;
            }
        }
    }

    // ---------- claim: what fails ----------

    function test_honestProofOneSecondOutsideTheWindow() public {
        bytes32[] memory p = _proof(0);
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDrop.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], p);
        vm.warp(EXPIRES);
        vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
        drop.claim(0, leaves[0], p);
        _assertUntouched(0);
    }

    /// @dev Far enough that a comparison of truncated timestamps would land back inside the window.
    function test_windowDoesNotReopenWhenTheTimestampWraps() public {
        bytes32[] memory p = _proof(0);
        uint256[4] memory times =
            [(uint256(1) << 32) + UNLOCK, (uint256(1) << 40) + UNLOCK, (uint256(1) << 64) + UNLOCK, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertFalse(drop.isWindowOpen());
            vm.expectRevert(TimeLockMerkleDrop.DropExpired.selector);
            drop.claim(0, leaves[0], p);
        }
    }

    function test_duplicateClaimKeepsTheFirstRecord() public {
        for (uint256 i; i < LEAVES; ++i) {
            vm.warp(UNLOCK);
            _claim(i);
            vm.warp(EXPIRES - 1);
            bytes32[] memory p = _proof(i);
            address[2] memory callers = [_account(i), stranger];
            for (uint256 j; j < 2; ++j) {
                vm.prank(callers[j]);
                vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
                drop.claim(_index(i), leaves[i], p);
            }
            (address who, bytes32 leaf, uint64 at) = drop.claimRecord(_index(i));
            assertEq(who, _account(i));
            assertEq(leaf, leaves[i]);
            assertEq(at, UNLOCK);
        }
    }

    function test_claimTwiceInOneTransaction() public {
        vm.warp(UNLOCK);
        DoubleClaimer twice = new DoubleClaimer();
        bytes memory data = _claimData(0);
        (bool first, bool second, bytes memory err) = twice.run(address(drop), data);
        assertTrue(first);
        assertFalse(second);
        assertEq(_selector(err), TimeLockMerkleDrop.AlreadyClaimed.selector);
    }

    function test_malformedProofsAreRefusedAndConsumeNothing() public {
        vm.warp(UNLOCK);
        bytes32[] memory good = _proof(0);
        assertEq(good.length, 3);

        bytes32[] memory truncated = new bytes32[](2);
        (truncated[0], truncated[1]) = (good[0], good[1]);
        bytes32[] memory extended = new bytes32[](4);
        (extended[0], extended[1], extended[2]) = (good[0], good[1], good[2]);
        bytes32[] memory reordered = new bytes32[](3);
        (reordered[0], reordered[1], reordered[2]) = (good[1], good[0], good[2]);

        _refused(leaves[0], truncated);
        _refused(leaves[0], extended);
        _refused(leaves[0], reordered);
        _refused(leaves[0], new bytes32[](0));
        _refused(leaves[0], new bytes32[](3));
        _refused(bytes32(0), good);
        _refused(leaves[1], good);
        _refused(bytes32(uint256(leaves[0]) ^ 1), good);

        _claim(0); // the failures above did not use the index up
        assertTrue(drop.isClaimed(0));
    }

    function _refused(bytes32 leaf, bytes32[] memory proof) private {
        assertFalse(drop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        drop.claim(0, leaf, proof);
        _assertUntouched(0);
        assertFalse(drop.isLeafClaimed(leaf));
    }

    /// @dev The leaf is what gets used up, whoever sends it and whichever index they name.
    function test_usedLeafIsRefusedUnderEveryOtherIndex() public {
        vm.warp(UNLOCK);
        bytes32[] memory p = _proof(0);
        _claim(0);
        assertTrue(drop.isLeafClaimed(leaves[0]));
        vm.warp(EXPIRES - 1);
        for (uint256 i = 1; i < LEAVES; ++i) {
            address[2] memory callers = [_account(0), stranger];
            for (uint256 j; j < 2; ++j) {
                vm.prank(callers[j]);
                vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
                drop.claim(_index(i), leaves[0], p);
            }
            _assertUntouched(_index(i));
            _claim(i); // the index is still free for its own leaf
        }
    }

    /// @dev No failure may use a leaf up: not a taken index, a wrong time or a wrong proof.
    function test_refusedClaimsLeaveTheLeafUsable() public {
        bytes32[] memory p = _proof(1);
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDrop.NotYetUnlocked.selector);
        drop.claim(1, leaves[1], p);
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        drop.claim(1, leaves[1], new bytes32[](0));
        _claim(0);
        vm.expectRevert(TimeLockMerkleDrop.AlreadyClaimed.selector);
        drop.claim(0, leaves[1], p);
        assertFalse(drop.isLeafClaimed(leaves[1]));
        _claim(1);
        assertTrue(drop.isLeafClaimed(leaves[1]));
        (address who,,) = drop.claimRecord(0);
        assertEq(who, _account(0));
    }

    /// @dev The root is public. For every tree it verifies with an empty proof, and must still not open a claim.
    function testFuzz_rootIsNeverATicket(bytes32 root, uint256 index, uint256 at, address caller) public {
        // The fixture finds the root by its bytes, so the replacement must differ from what it looks for.
        vm.assume(root != H19_ROOT);
        TimeLockMerkleDropH19 d = _deployWithRoot(root);
        vm.warp(bound(at, UNLOCK, EXPIRES - 1));
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        d.claim(index, root, new bytes32[](0));
        assertFalse(d.isClaimed(index));
        assertFalse(d.isLeafClaimed(root));
    }

    /// @dev The production root, untouched: a proof for some other tree must not open it.
    function test_productionRootRefusesForeignTree() public {
        TimeLockMerkleDropH19 real = new TimeLockMerkleDropH19();
        vm.warp(UNLOCK);
        for (uint256 i; i < LEAVES; ++i) {
            bytes32[] memory p = _proof(i);
            assertFalse(real.verifyLeaf(leaves[i], p));
            vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
            real.claim(_index(i), leaves[i], p);
        }
    }

    function test_claimRefusesEthAndTruncatedCalldata() public {
        vm.warp(UNLOCK);
        bytes memory data = _claimData(0);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok, "claim took ETH");

        // The proof's length still says three words; only two are there.
        bytes memory cut = new bytes(data.length - 32);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = data[i];
        }
        (ok,) = address(drop).call(cut);
        assertFalse(ok, "truncated calldata accepted");
        _assertUntouched(0);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_flippingAnyBitOfAProofBreaksIt(uint256 i, uint256 word, uint8 bit) public {
        i = bound(i, 0, LEAVES - 1);
        bytes32[] memory p = _proof(i);
        word = bound(word, 0, p.length);
        bytes32 leaf = leaves[i];
        bytes32 mask = bytes32(uint256(1) << bit);
        if (word == p.length) leaf ^= mask;
        else p[word] ^= mask;

        vm.warp(UNLOCK);
        assertFalse(drop.verifyLeaf(leaf, p));
        vm.expectRevert(TimeLockMerkleDrop.InvalidProof.selector);
        drop.claim(_index(i), leaf, p);
        _assertUntouched(_index(i));
    }

    /// @dev Trees of every shape from 2 to 24 leaves, odd sizes included, on the production bytecode.
    function testFuzz_everyLeafOfAnyTreeClaims(bytes32 seed, uint256 size, uint256 pick, uint256 at) public {
        size = bound(size, 2, 24);
        pick = bound(pick, 0, size - 1);
        at = bound(at, UNLOCK, EXPIRES - 1);
        bytes32[] memory tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(bytes.concat(keccak256(abi.encode(seed, i))));
        }
        TimeLockMerkleDropH19 d = _deployWithRoot(_rootOf(tree));
        bytes32[] memory p = _proofOf(tree, pick);
        vm.warp(at);
        assertTrue(d.verifyLeaf(tree[pick], p));
        vm.prank(stranger);
        d.claim(pick, tree[pick], p);
        (address who, bytes32 leaf, uint64 when) = d.claimRecord(pick);
        assertEq(who, stranger);
        assertEq(leaf, tree[pick]);
        assertEq(when, at);
    }

    // ---------- ETH and sweepAfterExpiry ----------

    function test_ethIsAcceptedBeforeDuringAndAfterTheWindowAndSweptWhole() public {
        uint256[4] memory times = [uint256(1), UNLOCK, EXPIRES - 1, EXPIRES];
        vm.deal(stranger, 4 ether);
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.prank(stranger);
            (bool ok,) = address(drop).call{value: 1 ether}("");
            assertTrue(ok);
        }
        vm.deal(address(drop), address(drop).balance + 1); // forced in, without a call
        vm.prank(OWNER);
        drop.sweepAfterExpiry(safe);
        assertEq(safe.balance, 4 ether + 1);
        assertEq(address(drop).balance, 0);
    }

    function test_unknownSelectorWithEthIsRefused() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(drop).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepIsGatedToTheExactSecond() public {
        vm.deal(address(drop), 1 ether);
        vm.startPrank(OWNER);
        vm.warp(EXPIRES - 1);
        vm.expectRevert(TimeLockMerkleDrop.NotYetExpired.selector);
        drop.sweepAfterExpiry(safe);
        assertEq(address(drop).balance, 1 ether);
        vm.warp(EXPIRES);
        drop.sweepAfterExpiry(safe);
        vm.stopPrank();
        assertEq(safe.balance, 1 ether);
    }

    function test_sweepRepeatsWithoutPayingTwice() public {
        vm.warp(EXPIRES);
        vm.startPrank(OWNER);
        drop.sweepAfterExpiry(safe); // nothing there yet
        assertEq(safe.balance, 0);
        vm.deal(address(drop), 3);
        drop.sweepAfterExpiry(safe);
        drop.sweepAfterExpiry(safe);
        assertEq(safe.balance, 3);
        vm.deal(address(drop), 5); // arrives after a sweep
        drop.sweepAfterExpiry(safe);
        vm.stopPrank();
        assertEq(safe.balance, 8);
    }

    function test_claimingGivesNoRightToSweep() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(UNLOCK);
        _claim(0);
        vm.warp(EXPIRES);
        vm.prank(_account(0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _account(0)));
        drop.sweepAfterExpiry(safe);
    }

    function test_sweepRightFollowsOwnershipAndEndsWithIt() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        drop.transferOwnership(stranger);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        drop.renounceOwnership();

        vm.prank(OWNER);
        drop.transferOwnership(stranger);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OWNER));
        drop.sweepAfterExpiry(safe);
        vm.prank(stranger);
        drop.sweepAfterExpiry(safe);
        assertEq(safe.balance, 1 ether);
    }

    /// @dev A refused recipient costs nothing: the ETH stays and the guard is released for the next attempt.
    function test_refusedRecipientsKeepTheEthSweepable() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);
        vm.startPrank(OWNER);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDrop.SelfRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        vm.expectRevert(TimeLockMerkleDrop.ZeroRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(address(drop).balance, 1 ether);
        drop.sweepAfterExpiry(safe);
        vm.stopPrank();
        assertEq(safe.balance, 1 ether);
    }

    /// @dev Also for an owner who received the role later, and before, during and after the window.
    function testFuzz_noOwnerCanRenounce(address next, uint256 at) public {
        vm.assume(next != address(0));
        vm.prank(OWNER);
        drop.transferOwnership(next);
        vm.warp(at);
        vm.prank(next);
        vm.expectRevert(TimeLockMerkleDrop.RenounceDisabled.selector);
        drop.renounceOwnership();
        assertEq(drop.owner(), next);
    }

    /// @dev Ownership is the re-entrant contract's, so the guard is the only thing that can stop the second sweep.
    function test_reentrantSweepIsStoppedByTheGuard() public {
        SwallowingReentrant thief = new SwallowingReentrant(drop);
        vm.prank(OWNER);
        drop.transferOwnership(address(thief));
        vm.deal(address(drop), 2 ether);
        vm.warp(EXPIRES);
        thief.sweep();
        assertTrue(thief.entered());
        assertFalse(thief.innerOk());
        assertEq(thief.innerError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(address(thief).balance, 2 ether);
        // The guard is released afterwards.
        vm.deal(address(drop), 1 ether);
        thief.sweep();
        assertEq(address(thief).balance, 3 ether);
    }

    function test_gasBurningRecipientLosesNothingAndBlocksNothing() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);
        address payable burner = payable(address(new GasBurner()));
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDrop.SweepFailed.selector);
        drop.sweepAfterExpiry{gas: 2_000_000}(burner);
        assertEq(address(drop).balance, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(safe);
        assertEq(safe.balance, 1 ether);
    }

    function test_recordsOutliveExpiryAndSweep() public {
        vm.warp(EXPIRES - 1);
        _claim(7);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES + 3650 days);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(safe);
        assertTrue(drop.isClaimed(type(uint256).max));
        (address who, bytes32 leaf, uint64 at) = drop.claimRecord(type(uint256).max);
        assertEq(who, _account(7));
        assertEq(leaf, leaves[7]);
        assertEq(at, EXPIRES - 1);
    }

    function testFuzz_onlyTheOwnerSweeps(address caller, uint128 amount, uint256 at) public {
        vm.assume(caller != OWNER);
        vm.deal(address(drop), amount);
        vm.warp(at);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller));
        drop.sweepAfterExpiry(safe);
        assertEq(address(drop).balance, amount);
    }

    // ---------- a wallet's gas ----------

    function test_walletGas_claim() public {
        vm.warp(UNLOCK);
        assertSameAtWalletGas(_account(3), address(drop), _claimData(3));
    }

    function test_walletGas_deposit() public {
        vm.deal(stranger, 1 ether);
        assertSameAtWalletGas(stranger, address(drop), 1 ether, "");
    }

    /// @dev sweepAfterExpiry looks at a call's result: a failed transfer must fail the sweep at every gas limit.
    function test_walletGas_sweepToAccount() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (safe)));
    }

    function test_walletGas_sweepToContractThatDoesWork() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);
        address payable busy = payable(address(new BusyReceiver()));
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (busy)));
    }

    /// @dev At any limit at all the sweep either pays in full or reverts with the balance kept.
    function testFuzz_sweepNeverSucceedsUnpaid(uint256 gasLimit) public {
        gasLimit = bound(gasLimit, 0, 600_000);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES);
        address payable busy = payable(address(new BusyReceiver()));
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{gas: gasLimit}(abi.encodeCall(drop.sweepAfterExpiry, (busy)));
        assertEq(busy.balance, ok ? 1 ether : 0);
        assertEq(address(drop).balance, ok ? 0 : 1 ether);
    }
}

contract DoubleClaimer {
    function run(address drop, bytes calldata data) external returns (bool first, bool second, bytes memory err) {
        (first,) = drop.call(data);
        (second, err) = drop.call(data);
    }
}
