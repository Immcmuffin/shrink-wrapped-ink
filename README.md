# Shrink Wrapped ($SHRINK) — Ink L2 contracts

Foundry suite for Shrink Wrapped on **Ink L2 (chain 57073)**. Solidity sources under `src/`, `script/`, and `test/` are the verified files intended for external security audit import.

## Core contracts

| Contract | File | Role |
|---|---|---|
| `ShrinkSealNFT` | [`src/ShrinkSealNFT.sol`](src/ShrinkSealNFT.sol) | ERC-721 pack token (`SHRINKPACK`). Minted, sealed, and ripped only by the immutable vault. Fully on-chain SVG + JSON `tokenURI`. Adminless. |
| `ShrinkPackVault` | [`src/ShrinkPackVault.sol`](src/ShrinkPackVault.sol) | Non-custodial seal vault for ERC-721 / ERC-1155 / ERC-20 baskets. Sealing burns `$SHRINK` to `0x…dEaD`. Tiers: Standard (10,000), Blind Booster (25,000), Collector Slab (50,000). Includes Light Mystery, commit-reveal BlindPool, and `ripSeal`. |
| `ShrinkStreakVault` | [`src/ShrinkStreakVault.sol`](src/ShrinkStreakVault.sol) | Native ETH streak-reward vault. 1-day epochs; weight = `tierBase × (1 + 2·min(days, 90) / 90)`. Bound once to the pack vault. |

Supporting files:

- `script/DeployShrinkWrapped.s.sol` — dry-run deployment planner (reads `SHRINK_TOKEN`)
- `test/ShrinkWrapped.t.sol` — unit and fuzz tests
- `test/ShrinkInkFork.t.sol` — Ink fork tests (skipped if the RPC is unreachable)
- `LAUNCH_KIT.md` — launch notes and design decisions

Compiler settings (`foundry.toml`): Solidity `0.8.26`, Cancun, optimizer on (200 runs), `via_ir = true`.

## Tests

Install [Foundry](https://book.getfoundry.sh/getting-started/installation), then from the repo root:

```bash
forge install foundry-rs/forge-std
forge test
```

Ink fork tests use `https://rpc-gel.inkonchain.com` (also named `ink` in `foundry.toml`):

```bash
forge test --match-path test/ShrinkInkFork.t.sol --fork-url ink
```
