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
  `NotYetUnlocked` (if `ts < UNLOCK_AT`), `DropExpired` (if `ts >= EXPIRES_AT`), `AlreadyClaimed`, then
  `InvalidProof` (OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`). A successful claim sets the index's
  bit in a packed `uint256` bitmap and stores `(msg.sender, leaf, uint64(block.timestamp))`. It then emits
  `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
- `isClaimed(index)`, `claimRecord(index)` and `verifyLeaf(leaf, proof)` are read-only views.
- `receive()` accepts optional native ETH and emits `Received`.
- `sweepAfterExpiry(address payable to)` is owner-only and protected by `nonReentrant`. It works only when
  `block.timestamp >= EXPIRES_AT`. It sends the whole ETH balance to `to`, reverts on a zero `to` and reverts with
  `SweepFailed` if the transfer fails.

## Assumptions and trust model (read before relying on claims)

- **How leaves are built is decided off-chain.** As the brief specifies, `claim` checks only that `leaf` is in the
  tree. It does **not** link the leaf to `index` or to `msg.sender`, and the claimant recorded is whoever sends the
  transaction first. Anyone who knows a leaf and its proof can claim it, under any index that is still free, and the
  same leaf can be used for several indices. OpenZeppelin's usual caveats also apply: an empty proof with
  `leaf == MERKLE_ROOT` verifies, and so does an inner node with its sub-proof. So any reader must treat the records
  as "first sender per index". The tests rely on the `leaf == root` case to exercise the real contract's success path.
  No value moves on a claim, so this affects attribution only, not funds. If claims must be bound to recipients, the
  leaf scheme and the contract need to change together (for example
  `leaf = keccak256(bytes.concat(keccak256(abi.encode(index, account))))`, checked on-chain).
- Builders can shift timestamps by a few seconds. That matters only at the window's edges.
- `uint64(block.timestamp)` is safe until about the year 584 billion.

## Operational responsibilities / After launch

- Nothing needs configuring after deployment: there are no setters.
- **Owner (`0x293a…CEf3`) powers:** only `sweepAfterExpiry` (after expiry) plus OpenZeppelin `Ownable`'s
  `transferOwnership` / `renounceOwnership`. Renouncing locks any ETH sent to the contract there forever.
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
`UNLOCK_AT` and `EXPIRES_AT - 1`. They also check reverts at `UNLOCK_AT - 1` and `EXPIRES_AT`, duplicate and invalid
claims, that bitmap entries stay independent, and that sweeping is limited by time and owner, blocked against
reentrancy and refused for a rejecting or zero recipient.
Dependencies are vendored as plain files: `lib/forge-std` v1.9.7 and `lib/openzeppelin-contracts` v5.1.0.
Passing tests are not an audit. Slither was not available here.
