# TimeLockMerkleDropH19 — Hour 19 of 24, Secret Santa (#simsanta) for cee.wtf

*Hour 19 — Concord Crash: Three Voice-Led Chord Tones on the Edge*

This is a contracts-only (`evm_contracts`) launch on **Sepolia (chain id 11155111)**. It has one deployed contract,
`TimeLockMerkleDropH19` (`src/TimeLockMerkleDropH19.sol`). That contract inherits the shared logic in
`src/TimeLockMerkleDrop.sol`, an abstract contract that is never deployed by itself.

It is a time-locked Merkle claim **vault without a token**. A claim writes an on-chain record of who claimed which index and when.
It mints nothing, holds no token, charges no fee, cannot be paused and has no proxy or upgrade path.

## Deployment parameters (all baked in, zero constructor arguments)

| Value | Setting |
|---|---|
| `symbol()` | `"TLMD19"` |
| `totalSupply()` | `0` |
| `DROP_HOUR` | `19` |
| `UNLOCK_AT` | `1798718400` (2026-12-31T12:00:00Z) |
| `EXPIRES_AT` | `1798804800` (2027-01-01T12:00:00Z), giving a window of exactly 86400 s |
| `MERKLE_ROOT` | `0xcad2bce2dc22c75f0f2826b5ef74bf889235bd0dc80ffcb5a6d47b265bc85bd9` |
| `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` (launch owner, constant `LAUNCH_OWNER`) |

The constructor takes no arguments and never reads `block.timestamp`, so it cannot revert whatever the deploy time is
(a fuzz test covers this). It calls no other contract. In the manifest, `constructorArgs` is empty.
Compiler: solc 0.8.26 (pinned in `foundry.toml`; the sources declare `^0.8.24`), optimizer on with 200 runs,
`bytecode_hash = "none"`.

## Behaviour

- `isWindowOpen()` is `UNLOCK_AT <= block.timestamp < EXPIRES_AT`.
- `claim(index, leaf, proof)` checks in this order:
  `NotYetUnlocked` (if `ts < UNLOCK_AT`), `DropExpired` (if `ts >= EXPIRES_AT`), `AlreadyClaimed` (the index was
  claimed, or this leaf was already used under any index), then `InvalidProof` (the proof is empty, or OpenZeppelin
  `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` fails). A successful claim sets the index's bit in a packed `uint256`
  bitmap, marks the leaf as used and stores `(msg.sender, leaf, uint64(block.timestamp))`. It then emits
  `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
- `isClaimed(index)`, `isLeafClaimed(leaf)`, `claimRecord(index)` and `verifyLeaf(leaf, proof)` are read-only views.
  `verifyLeaf` is the plain `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` the brief asks for. `claim` is stricter, so
  an eligibility check should be `proof.length > 0 && verifyLeaf(leaf, proof) && !isLeafClaimed(leaf)`.
- `receive()` accepts optional native ETH and emits `Received`.
- `sweepAfterExpiry(address payable to)` is owner-only and protected by `nonReentrant`. It works only when
  `block.timestamp >= EXPIRES_AT`. It sends the whole ETH balance to `to`. It reverts with `ZeroRecipient` for the zero
  address, with `SelfRecipient` for the drop itself (its own `receive()` would take the ETH straight back) and with
  `SweepFailed` if the transfer fails.
- `renounceOwnership()` is disabled (`RenounceDisabled`), so the sweep always has an owner and ETH sent to the
  contract cannot be locked that way.

## Assumptions and trust model (read before relying on claims)

- **Leaves are opaque.** As the brief specifies, `claim` receives a ready-made `bytes32 leaf` and checks that it is in
  the tree. The contract does not know how a leaf was built, so it cannot link a leaf to `index` or to `msg.sender`.
  What it does guarantee:
  - **The public root is not a ticket.** An empty proof is refused, so `claim(index, MERKLE_ROOT, [])` reverts with
    `InvalidProof` for every caller and index.
  - **One claim per index and one claim per leaf.** A leaf and its proof cannot be replayed under a second index, so
    there are never more successful claims than tree nodes that verify.
- **What it does not guarantee** (each needs the leaf scheme, which only the requester has):
  - *First sender wins.* The claimant recorded is whoever lands a valid `(leaf, proof)` first. Someone who copies a
    pending claim from the mempool and is mined first becomes the claimant, and the leaf is then used up. Keep leaves
    and proofs private until their holder has claimed, or treat the records as "first sender per leaf".
  - *The index is the caller's choice.* A leaf holder may claim under any free index, including one meant for someone
    else; that person must then pick another free index. `isClaimed(i)` means "some leaf was claimed under i".
  - *Inner nodes.* OpenZeppelin's `MerkleProof` accepts an inner node of the tree with its shortened (non-empty) proof.
    Refusing these needs a fixed proof length or leaves hashed on-chain, and both depend on how the root was built.
    Inner nodes become public with the proofs, each can be used once, and no value moves on a claim.
- **Requirements on the Hour-19 tree** (for the requester to confirm, the contract cannot check them):
  the tree behind `MERKLE_ROOT` has **at least two leaves** (a one-leaf tree has `leaf == root` and an empty proof,
  which is refused, so it could never be claimed), was built with OpenZeppelin's sorted-pair hashing, and contains
  **no duplicate leaves** (a leaf value can be claimed once).
- If claims must be bound to recipients, the leaf scheme and the contract have to change together, for example
  `leaf = keccak256(bytes.concat(keccak256(abi.encode(index, account))))` recomputed on-chain. That closes all three
  open points above but is only correct if the fixed root was built that way.
- No value moves on a claim, so all of this concerns the claim records, not funds.
- Builders can shift timestamps by a few seconds. That matters only at the window's edges.
- `uint64(block.timestamp)` is safe until about the year 584 billion.

## Operational responsibilities / After launch

- Nothing needs configuring after deployment: there are no setters.
- **Owner (`0x293a…CEf3`) powers:** only `sweepAfterExpiry` (after expiry) plus OpenZeppelin `Ownable`'s one-step
  `transferOwnership`, which hands the sweep right to another address (the zero address is refused). Transferring to
  an address nobody controls would lock any ETH in the contract, so check the new owner first. `renounceOwnership` is
  disabled. The owner has no say over claims.
- The requester (or the cee.wtf front-end) publishes the leaves and proofs for `MERKLE_ROOT`. The contract cannot
  rebuild them.
- After 2027-01-01T12:00:00Z the owner may sweep any ETH that was sent in.
- Deployment goes through IMD's factory from the built bytecode. `script/DeployTimeLockMerkleDropH19.s.sol` exists for
  local rehearsal only: it reads no environment and holds no keys.

## Build and test

```
forge build
forge test        # unit, fuzz and vm.warp boundary tests in test/TimeLockMerkleDropH19.t.sol
forge fmt --check
```

The tests use `DropHarness`, which has the same logic and times with a known 4-leaf tree, to show valid proofs at
`UNLOCK_AT` and `EXPIRES_AT - 1` (no leaf of the real root is known here, so the deployed contract's success path is
exercised through that harness). They also check reverts at `UNLOCK_AT - 1` and `EXPIRES_AT`, duplicate and invalid
claims, that the root and any empty proof are refused on the deployed contract and the harness, that a leaf cannot be
replayed under another index or by another sender, that bitmap entries stay independent, and that sweeping is limited
by time and owner, blocked against reentrancy, refused for a rejecting, zero or self recipient and cannot be orphaned
by `renounceOwnership`.
Dependencies are vendored as plain files: `lib/forge-std` v1.9.7 and `lib/openzeppelin-contracts` v5.1.0.
Passing tests are not an audit. Slither was not available here.
