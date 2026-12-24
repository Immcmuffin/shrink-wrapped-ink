# Shrink Wrapped ($SHRINK) — Ink L2 contracts

Foundry suite for Shrink Wrapped on **Ink L2 (chain 57073)**, hardened after the IMD audit (job `44409cd0-2da7-4a07-9b52-ed949c2fc9ec`) and extended with the QUOTRONS ecosystem integration.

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
- A pack holding a Hardwired QUOTRON plus a Templar or PRTSCN gets a flat **1.25×** boost, snapshotted at seal time (at pool close for blind packs), so removing a collection later never slashes sealed packs.
- Rewards are 100% ETH-denominated.

## Audit fixes

Critical #1, High #2–3, Medium #4–8, and Lows #12–19 from `imd-audit-report.md` are fixed, with regression tests in `test/ShrinkRegression.t.sol`.

Supporting files:

- `script/DeployShrinkWrapped.s.sol` — dry-run deployment planner (reads `SHRINK_TOKEN`, optional `ALLOWLIST_CURATOR`; deploys the router at 75/25)
- `test/ShrinkWrapped.t.sol` — unit and fuzz tests
- `test/ShrinkRegression.t.sol` — audit-fix and QUOTRONS regression tests
- `test/ShrinkInkFork.t.sol` — Ink fork tests (skipped if the RPC is unreachable)
- `LAUNCH_KIT.md` — launch notes and design decisions
- `imd-audit-report.md` — IMD audit report

Compiler settings (`foundry.toml`): Solidity `0.8.26`, Cancun, optimizer on (200 runs), `via_ir = true`, `bytecode_hash = "none"`.

## Tests

Install [Foundry](https://book.getfoundry.sh/getting-started/installation), then from the repo root:

```bash
forge install foundry-rs/forge-std
forge test
```

Current result: **71 passed, 0 failed**.

Ink fork tests use `https://rpc-gel.inkonchain.com` (also named `ink` in `foundry.toml`):

```bash
forge test --match-path test/ShrinkInkFork.t.sol --fork-url ink
```

Nothing in this repository has been deployed or broadcast.
