# Shrink Wrapped ($SHRINK) — Ink L2 contracts

Foundry suite for Shrink Wrapped on **Ink L2 (chain 57073)**, hardened after the IMD audit (job `44409cd0-2da7-4a07-9b52-ed949c2fc9ec`), the IMD re-audit (job `1d1c1207-b400-4912-a0fa-d01af2e44141`), and the final IMD re-audit (job `676657c6-ea23-41d0-9132-7d81e4152325`) of commit `a16f4a3d1dd51b238541bab9ebe17943cccc317a`.

Ink's block gas limit is 30,000,000. The limit that binds a single transaction is the EIP-7825 cap of **16,777,216** gas.

## Core contracts

| Contract | File | Role |
|---|---|---|
| `ShrinkSealNFT` | [`src/ShrinkSealNFT.sol`](src/ShrinkSealNFT.sol) | ERC-721 pack token (`SHRINKPACK`). Minted, sealed, and ripped only by the immutable vault. Fully on-chain SVG + JSON `tokenURI`. Adminless. Rejects transfers to protocol contracts and marks ripped packs as torn. |
| `ShrinkPackVault` | [`src/ShrinkPackVault.sol`](src/ShrinkPackVault.sol) | Non-custodial seal vault for ERC-721 / ERC-1155 / ERC-20 baskets. Sealing burns `$SHRINK` to `0x…dEaD`. Tiers: Standard (10,000), Blind Booster (25,000), Collector Slab (50,000). Includes Light Mystery, commit-reveal BlindPool, `ripSeal`, `ripSealPartial`, and `releaseItems`. Pack state is read with `seals(uint256)`. |
| `ShrinkStreakVault` | [`src/ShrinkStreakVault.sol`](src/ShrinkStreakVault.sol) | Native ETH streak-reward vault. 1-day epochs; weight = `tierBase × (1 + 2·min(days, 90) / 90) × profile`. Bound once to the pack vault. Holds the curator-managed streak-eligibility allowlist. |
| `ShrinkFeeRouter` | [`src/ShrinkFeeRouter.sol`](src/ShrinkFeeRouter.sol) | Immutable, adminless ETH splitter for Hookit creator fees: **75%** to `ShrinkStreakVault`, **25%** to the QUOTRONS Rewards Converter / Terminal Pot (`0x5Fb504eE305e3d124FA8d7FC5DbfA670F34fe66B`). If the converter rejects ETH, the streak share is still paid and the QUOTRONS share waits in `quotronsPending` until anyone calls `flushQuotrons()`. |

## Launch settings (locked by Chris, Dec 24, 2026)

- `$SHRINK` Hookit hook tax: **1.5%** (total swap fee **2.5%** = 1% Hookit base + 1.5% hook tax).
- `ShrinkFeeRouter` split: **75/25** (`streakBps = 7500`).

## QUOTRONS ecosystem integration

- Sealing stays permissionless for any Ink asset.
- Streak rewards default to requiring at least one allowlisted collection: **Hardwired QUOTRONS** (`0x69b56842c64bBEAa58A7B7659761059E34147Be1`), **Templars of the Storm** (`0x46625E7de9894D83fca49E79cB53B5C25550cE99`), **PRTSCN** (`0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448`).
- A pack holding a Hardwired QUOTRON plus a Templar or PRTSCN gets a flat **1.25×** boost, snapshotted at seal time (at pool close for blind packs), so removing a collection later never slashes sealed packs. Hardwired status is read live from `hardwiredOwnerOf(id)` on `0x69b56842c64bBEAa58A7B7659761059E34147Be1`; a terminal the collection reports as not hardwired (`hardwiredOwnerOf == 0`) does not count as eligible or boosted.
- Rewards are 100% ETH-denominated.

## Audit status

The first IMD audit (`imd-audit-report.md`, job `44409cd0`), the re-audit of commit `3aa7de3` (job `1d1c1207`), and the final re-audit of commit `a16f4a3` (job `676657c6`) are the source of the findings below. Regression tests live in `test/ShrinkRegression.t.sol`, `test/ShrinkReaudit.t.sol`, and `test/ShrinkFinalAudit.t.sol`.

### Final re-audit findings (job `676657c6`)

Gas figures below are from `forge test` with `vm.cool` on the vault, streak vault, seal NFT, and item tokens, so the measured call pays cold-storage costs. Each call is also sent with a 16,777,216 gas ceiling.

| # | Severity | Disposition |
|---|---|---|
| 1 | High | **Fixed.** `closeBlindPool` only freezes the pool and runs one bounded chunk. Anyone can call `continueBlindPoolClose` until `closeComplete`. Profile walk is 4 slots per call; streak registration is 64 packs per call. Cold `closeBlindPool` of a 1,024-pack Standard pool: **111,768** gas. Worst cold `continueBlindPoolClose`: **1,540,039** gas. A 16×12 Collector Slab close chunk: **303,218** gas. All are under the Ink 16,777,216 per-tx cap. Reveal stays blocked until close completes. |
| 2 | Medium | **Fixed.** Blind packs keep profile 0 until registration, so `onBlindPoolClosed` skips `_settle` and sets `nextEpoch` to `closedEpochs`. Cold close after **365** funded epochs: **111,777** gas. Blind packs still earn nothing for epochs before registration, and the streak vault stays solvent. |
| 3 | Medium | **Fixed.** The curator stocks every slot, then calls `openSales`. `buyBlindPack` reverts `SalesNotOpen` before that, and `addBlindSlot` reverts `SalesStarted` after it. |
| 4 | Low | **Fixed.** Anyone can `pinFallbackEntropy` while the armed hash is retrievable. A pinned draw finalizes even after the history window. If nobody pins and the hash expires, the block NUMBER is mixed as a skip marker and a new window is armed so the pool cannot stick. Reveal-or-abstain remains a curator trust assumption. |
| 5 | Low | **Fixed.** Permissionless `advanceShuffle(poolId, maxSteps)` advances at most 200 Fisher-Yates positions. A rip or surplus recovery that still needs more than 200 steps reverts `ShuffleNotReady`. Worst cold `advanceShuffle`: **8,199,104** gas. Cold high-index rip after the table is advanced: **311,570** gas. |
| 6 | Low | **Fixed.** `recoverSurplusItemFullGas(poolId, position, index, to)` lets the creator name a recipient, with the same forbidden addresses as `releaseItemFullGas`. |
| 7 | Low | **Fixed.** ERC-721 pulls require `ownerOf(id) == msg.sender` before `safeTransferFrom` and `ownerOf(id) == address(this)` after. |
| 8 | Info | **Fixed.** `hardwiredOwnerOf` is a `staticcall` capped at 100,000 gas that copies at most 32 bytes of return data. A burning probe costs the pool its boost, and close still completes. |
| 9 | Info | **Fixed.** This README lists current dispositions, the 16,777,216 per-tx cap, and the measured gas figures. |

### Prior re-audit findings (job `1d1c1207`)

| # | Severity | Disposition |
|---|---|---|
| 1 | Critical | **Fixed.** Blind packs have zero weight until close registration and set `nextEpoch` to the registration epoch before the pool profile is written. |
| 2 | High | **Fixed.** Close is batched (see final re-audit #1). The old one-shot 128-pack measurement is no longer the close path. |
| 3 | Medium | **Fixed.** Expired unpinned close entropy ends the curator reveal right (`EntropyExpired`). Fallback pinning is covered by final re-audit #4. |
| 4 | Medium | **Fixed.** Slots freeze at `openSales`, which the curator calls after stocking (final re-audit #3). |
| 5 | Medium | **Fixed.** Ripper-only `releaseItemFullGas` forwards all gas, reverts on failure, and may name a recipient. |
| 6 | Low | **Fixed.** Starved `releaseItems` / `_tryRelease` reverts `InsufficientGas` instead of recording a skip. |
| 7 | Low | **Fixed.** `onPackTransfer` settles every closed epoch earned by the seller. |
| 8 | Low | **Fixed.** `claim` persists progress through leading zero-reward epochs; `pendingRewards` walks every closed epoch; permissionless `settle(tokenId)` is available. |
| 9 | Low | **Accepted / deferred.** End-of-epoch weight split is the documented reward rule. Changing it (time-weighting, or sealing-before-epoch-start) is a product decision. Permissionless `ShrinkFeeRouter.distribute()` timing remains a trust assumption. |
| 10 | Low | **Accepted / deferred.** `notifyRipped` still clears only the single-token approval. Operator (`setApprovalForAll`) listings can still move a freshly ripped souvenir; buyers should check `isTornWrapper()`. |
| 11 | Low | **Accepted / deferred.** Rebasing / balance-changing ERC-20s are still released as the recorded amount. Do not seal rebasing tokens. |
| 12 | Low | **Accepted / deferred.** Transfer credit is booked to the transferring address. A contract that holds a pack must be able to call `withdrawCredit()` or those rewards stay in the vault. |
| 13 | Low | **Fixed.** See final re-audit #5. Caps remain 1024 packs / 2048 slots. |
| 14 | Low | **Fixed.** Surplus recovery is per item. `recoverSurplusItemFullGas` is the uncapped creator retry and may name a recipient. |
| 15 | Low | **Fixed.** `_expectingPull` is scoped to the `(token, tokenId)` being pulled. |
| 16 | Low | **Fixed.** An ERC-20 deposit is rejected if `ownerOf(amount)` returns the vault (non-ERC-165 NFTs). |
| 17 | Low | **Fixed.** Hardwired QUOTRON eligibility and boost require live `hardwiredOwnerOf(id) != 0`, probed with a 100,000 gas cap. |
| 18 | Info | **Partially fixed.** `totalAllocated` NatSpec now describes a cumulative settled total. No on-chain solvency assert was added. |
| 19 | Info | **Accepted.** Deploy script still falls back to `msg.sender` if `ALLOWLIST_CURATOR` is unset. Set the curator explicitly to a multisig or timelock before any broadcast. |
| 20 | Info | **Accepted.** QUOTRONS 25% has no exit other than the converter. |
| 21 | Info | **Accepted.** QUOTRONS is an upgradeable proxy; validator policy can strand sealed terminals. Direct-push and current level-3 release are covered by Ink fork tests. The `hardwiredOwnerOf` probe is gas-capped. |
| 22 | Info | **Fixed.** This README lists current dispositions and trust assumptions. |

### Remaining trust assumptions

- Contracts are immutable and adminless. Defects cannot be patched after deployment.
- The allowlist curator can add or remove collections and thereby steer who earns streak ETH. The curator cannot touch ETH or packed assets.
- Blind-pool reveal entropy uses block hashes (plus the curator secret). The Ink sequencer that chooses block contents is a trust assumption for every candidate hash.
- If close entropy expires unpinned, the curator cannot reveal; anyone may finalize through the two-step fallback after `REVEAL_GRACE`.
- If fallback entropy expires unpinned, that draw is discarded and a new window is armed. Pin with `pinFallbackEntropy` while the hash is retrievable (about 8,191 blocks on Ink).
- Reveal-or-abstain: only the curator knows the secret, so the curator can stay silent and force the fallback. Surplus recovery is unchanged after a fallback.
- Surplus slots are allowed only if stocked **before** `openSales`. Buyers see a fixed slot set once sales are open.
- A large pool close is permissionless but multi-transaction: anyone must call `continueBlindPoolClose` until `closeComplete`. Packs registered after later epochs have closed skip those epochs, because the epoch divisors did not include them.
- Direct-push ERC-721C sealing, Hardwired QUOTRON 1.25× combo boost, and the `ShrinkFeeRouter` 75/25 split are unchanged.

Supporting files:

- `script/DeployShrinkWrapped.s.sol` — dry-run deployment planner (reads `SHRINK_TOKEN`, optional `ALLOWLIST_CURATOR`; deploys the router at 75/25)
- `test/ShrinkWrapped.t.sol` — unit and fuzz tests
- `test/ShrinkRegression.t.sol` — first-audit and QUOTRONS regression tests
- `test/ShrinkReaudit.t.sol` — re-audit regression and gas tests
- `test/ShrinkFinalAudit.t.sol` — final re-audit regression and cold-storage gas tests
- `test/ShrinkInkFork.t.sol` — Ink fork tests (skipped if the RPC is unreachable)
- `LAUNCH_KIT.md` — launch notes and design decisions
- `imd-audit-report.md` — first IMD audit report

Compiler settings (`foundry.toml`): Solidity `0.8.26`, Cancun, optimizer on (200 runs), `via_ir = true`, `bytecode_hash = "none"`.

## Tests

Install [Foundry](https://book.getfoundry.sh/getting-started/installation), then from the repo root:

```bash
forge install foundry-rs/forge-std
forge test
```

Current result: **115 passed, 0 failed**.

Ink fork tests use `https://rpc-gel.inkonchain.com` (also named `ink` in `foundry.toml`):

```bash
forge test --match-path test/ShrinkInkFork.t.sol --fork-url ink
```

Nothing in this repository has been deployed or broadcast.

## Direct-push ERC-721 staging (ERC721-C / Transfer-Validator collections)

Some Ink collections, notably **Hardwired QUOTRONS** (`0x69b56842c64bBEAa58A7B7659761059E34147Be1`), enforce Limit Break's Transfer Validator (`0xA000027A9B2802E1ddf7000061001e5c005A0000`) at security level 3. At that level the validator refuses transfers made by an operator the collection owner has not allowlisted, so the usual approve + `sealPack` pull reverts with `StrictAuthorizedTransferSecurityRegistry__UnauthorizedTransfer()`. Holders can seal these NFTs without any allowlisting by pushing them in directly:

1. The holder calls `safeTransferFrom(holder, vault, tokenId)` on the NFT contract. Because the holder is both caller and sender, the validator allows it. `ShrinkPackVault.onERC721Received` records the NFT in `stagedERC721Owner[token][tokenId] = holder` and emits `ERC721Staged`.
2. The holder calls `sealPack` (or, as a blind-pool curator, `addBlindSlot`) listing that NFT. The vault sees its own staging record for `msg.sender`, clears it, checks that it still owns the NFT, and wraps it without a `transferFrom`.
3. To back out, the holder calls `withdrawStagedERC721(token, tokenId)`. Only the recorded depositor can do this, and the NFT goes back to them.

Safety rules:
- Only direct holder pushes are staged. Pushes by a third-party operator (`operator != from`) and mints straight to the vault (`from == address(0)`) revert with `DirectPushOnly()`.
- Only the depositor can seal or withdraw a staged NFT. Another account listing it falls back to the normal pull, which fails because the vault already holds it.
- The vault's own pulls are never staged (the expected `(token, tokenId)` is recorded for the pull), and neither are ShrinkSealNFT packs. Any other NFT that arrives during a pull is staged or rejected under the normal direct-push rules.
- Holders must use `safeTransferFrom`. A plain `transferFrom` into the vault skips the receiver hook, so the NFT is not staged and cannot be recovered.
- A staged NFT sits in the vault until its depositor seals or withdraws it. Nothing else can move it, and the vault stays adminless with no sweep.

Live Ink fork tests in `test/ShrinkInkFork.t.sol` use real Hardwired QUOTRON #1. They show that approve + `sealPack` reverts at the validator, and that direct push, `sealPack`, `ripSeal`, and `withdrawStagedERC721` all succeed.
