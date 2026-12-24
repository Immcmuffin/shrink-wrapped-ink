# Shrink Wrapped ($SHRINK) — Path A Launch Kit
Ink L2 (chain 57073) · Hookit Factory v3 · prepared Dec 24, 2026

**Status: prepared only.** Nothing has been launched, deployed, signed or broadcast. Every on-chain step waits for Chris's explicit go-ahead.

## Decisions locked by Chris (Dec 24, 2026)
- Name: **Shrink Wrapped** · Ticker: **SHRINK** ($SHRINK)
- Heat-seal burns: **10,000** Standard Seal · **25,000** Blind Booster · **50,000** Collector Slab (18-decimal units, sent to `0x…dEaD`)
- Launch path: **Path A** — live Factory v3 `0x8098eD381d8145682618Eb2de779dB0d06d4050a` + standalone `ShrinkPackVault` / `ShrinkSealNFT` / `ShrinkStreakVault`. Path B (Workshop plugin on Factory C) is the future upgrade.

## Hookit launch settings (Factory v3)
| Setting | Value |
|---|---|
| Name | `Shrink Wrapped` |
| Ticker | `SHRINK` |
| Pair | ETH (default) — USDG `0xe343167631d89B6Ffc58B88d6b7fB0228795491D` is the alternative |
| Hook tax | 3% (draft; total fee 4% = 1% base + 3% hook tax, under the 10% cap) |
| Auto-Burn | 50% of the hook pot (draft) — Heat-Seal supply compression |
| Hook → Creator | 50% of the hook pot (draft) — claimed by the launching wallet from the FeeEscrow and forwarded to `ShrinkStreakVault.fundRewards()` |
| Anti-Snipe / Anti-MEV | on (launch-protection defaults) |
| Logo | `/workspace/shrink-wrapped-ink/art/shrink-wrapped-logo.jpg` (1024×1024) |
| Banner | `/workspace/shrink-wrapped-ink/art/shrink-wrapped-banner.jpg` (1280×720) |

The hook-pot split (50/50) is still a draft; Chris has not confirmed it.

Description (150 characters):

> Vacuum-seal Ink NFTs & tokens into tradable Mint-in-Box packs. Keep the seal intact to build streak weight—or rip the plastic to reveal what's inside.

Agent/API form (dry run first):

```json
{
  "name": "Shrink Wrapped",
  "symbol": "SHRINK",
  "description": "Vacuum-seal Ink NFTs & tokens into tradable Mint-in-Box packs. Keep the seal intact to build streak weight—or rip the plastic to reveal what's inside.",
  "hookTaxPct": 3,
  "modules": {
    "antiSnipe": true,
    "antiMev": true,
    "autoBurn": true,
    "autoBurnPct": 50,
    "hookToCreator": true,
    "hookToCreatorPct": 50
  },
  "dryRun": true
}
```

## Contracts (`/workspace/shrink-wrapped-ink`)
| File | Purpose |
|---|---|
| `src/ShrinkSealNFT.sol` | ERC-721 pack NFT, minted only by the vault; on-chain SVG + JSON metadata (sealed badge → torn-wrapper souvenir); notifies the streak vault on transfer |
| `src/ShrinkPackVault.sol` | Non-custodial seal vault: ERC-721 / ERC-1155 / ERC-20 baskets, fee-on-transfer accounting, tier burns to `0x…dEaD`, item caps 4 / 8 / 12, Light Mystery, commit-reveal BlindPool, `ripSeal` |
| `src/ShrinkStreakVault.sol` | ETH streak-reward vault, 1-day epoch accumulator, weight = tierBase × (1 + 2·min(days,90)/90) |
| `script/DeployShrinkWrapped.s.sol` | Dry-run deployment planner (reads `SHRINK_TOKEN`) |
| `test/ShrinkWrapped.t.sol` | Unit + fuzz tests |
| `test/ShrinkInkFork.t.sol` | Ink fork tests |

Test status: `forge test` → 33 passed, 0 failed (28 unit/fuzz + 5 Ink fork).

## Steps to go live (each needs Chris's approval)
1. Launch **Shrink Wrapped / SHRINK** on Hookit Factory v3 with the settings above (UI at hookit.fun/launch, or the API with `dryRun: true` first). Record the token address.
2. Dry-run the pack contracts:
   ```bash
   cd /workspace/shrink-wrapped-ink
   SHRINK_TOKEN=<live $SHRINK address> forge script script/DeployShrinkWrapped.s.sol --rpc-url https://rpc-gel.inkonchain.com
   ```
3. After approval, deploy for real (same command plus `--broadcast` and the deployer wallet), then verify the three contracts on the Ink explorer.
4. Fund the streak vault by forwarding the claimed Hook → Creator fees to `ShrinkStreakVault` (anyone can call `fundRewards()`; this forward is a manual step on Path A).

## Known design notes
- Item caps implemented as specified for this build: Standard 4, Blind Booster 8, Collector Slab 12 (the earlier spec page listed 8 / 8 / 4).
- The streak vault address is bound once by the vault deployer right after deployment; after that nothing is configurable.
- Blind pool fallback: if the curator never reveals, anyone can finalize after the reveal deadline using a recent block hash, which the block producer can influence.
- `pendingRewards` is a view and only counts epochs closed by the last state-changing call; calling `sync()` first gives the current figure.
- The vault and NFT contracts assume $SHRINK uses 18 decimals, as standard Hookit coins do.
