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
| Hook tax | **1.5%** (locked by Chris, Dec 24, 2026; total swap fee **2.5%** = 1% Hookit base + 1.5% hook tax) |
| Auto-Burn | 50% of the hook pot (draft) — Heat-Seal supply compression |
| Hook → Creator | 50% of the hook pot (draft) — claimed by the launching wallet from the FeeEscrow and forwarded to `ShrinkStreakVault.fundRewards()` |
| Anti-Snipe / Anti-MEV | on (launch-protection defaults) |
| Logo | `/workspace/shrink-wrapped-ink/art/shrink-wrapped-logo.jpg` (1024×1024) |
| Banner | `/workspace/shrink-wrapped-ink/art/shrink-wrapped-banner.jpg` (1280×720) |

The hook-pot split (50/50) is still a draft; Chris has not confirmed it.

## Fee routing and streak eligibility (locked / added after the IMD audit)
| Setting | Value |
|---|---|
| `ShrinkFeeRouter` split | **75/25** (locked by Chris, Dec 24, 2026): `streakBps = 7500`, so 75% of routed ETH goes to `ShrinkStreakVault.fundRewards()` and 25% to the QUOTRONS Rewards Converter / Terminal Pot `0x5Fb504eE305e3d124FA8d7FC5DbfA670F34fe66B` |
| QUOTRONS leg isolation | If the converter rejects ETH, the streak share is still paid and the QUOTRONS share waits in `quotronsPending`; anyone can retry with `flushQuotrons()` |
| Streak allowlist | Hardwired QUOTRONS `0x69b56842c64bBEAa58A7B7659761059E34147Be1`, Templars of the Storm `0x46625E7de9894D83fca49E79cB53B5C25550cE99`, PRTSCN `0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448` |
| Combo boost | Flat **1.25x** when a pack holds a Hardwired QUOTRON plus a Templar or PRTSCN; snapshotted at seal time (at pool close for blind packs) |
| Rewards | 100% ETH-denominated. Sealing stays permissionless for any Ink asset; the allowlist only affects streak-reward eligibility |

With `ShrinkFeeRouter` deployed, the Hook -> Creator fees are sent to the router, and anyone can call `distribute()`.

Description (150 characters):

> Vacuum-seal Ink NFTs & tokens into tradable Mint-in-Box packs. Keep the seal intact to build streak weight—or rip the plastic to reveal what's inside.

Agent/API form (dry run first):

```json
{
  "name": "Shrink Wrapped",
  "symbol": "SHRINK",
  "description": "Vacuum-seal Ink NFTs & tokens into tradable Mint-in-Box packs. Keep the seal intact to build streak weight—or rip the plastic to reveal what's inside.",
  "hookTaxPct": 1.5,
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
| `src/ShrinkFeeRouter.sol` | Immutable 75/25 ETH splitter: ShrinkStreakVault / QUOTRONS Terminal Pot, with `quotronsPending` + `flushQuotrons()` |
| `script/DeployShrinkWrapped.s.sol` | Dry-run deployment planner (reads `SHRINK_TOKEN`) |
| `test/ShrinkWrapped.t.sol` | Unit + fuzz tests |
| `test/ShrinkInkFork.t.sol` | Ink fork tests |

Test status: `forge test` → 105 passed, 0 failed.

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

## Direct-push ERC-721 staging (ERC721-C / Transfer-Validator collections)

Some Ink collections, notably **Hardwired QUOTRONS** (`0x69b56842c64bBEAa58A7B7659761059E34147Be1`), enforce Limit Break's Transfer Validator (`0xA000027A9B2802E1ddf7000061001e5c005A0000`) at security level 3. At that level the validator refuses transfers made by an operator the collection owner has not allowlisted, so the usual approve + `sealPack` pull reverts with `StrictAuthorizedTransferSecurityRegistry__UnauthorizedTransfer()`. Holders can seal these NFTs without any allowlisting by pushing them in directly:

1. The holder calls `safeTransferFrom(holder, vault, tokenId)` on the NFT contract. Because the holder is both caller and sender, the validator allows it. `ShrinkPackVault.onERC721Received` records the NFT in `stagedERC721Owner[token][tokenId] = holder` and emits `ERC721Staged`.
2. The holder calls `sealPack` (or, as a blind-pool curator, `addBlindSlot`) listing that NFT. The vault sees its own staging record for `msg.sender`, clears it, checks that it still owns the NFT, and wraps it without a `transferFrom`.
3. To back out, the holder calls `withdrawStagedERC721(token, tokenId)`. Only the recorded depositor can do this, and the NFT goes back to them.

Safety rules:
- Only direct holder pushes are staged. Pushes by a third-party operator (`operator != from`) and mints straight to the vault (`from == address(0)`) revert with `DirectPushOnly()`.
- Only the depositor can seal or withdraw a staged NFT. Another account listing it falls back to the normal pull, which fails because the vault already holds it.
- The vault's own pulls are never staged (guarded by an internal `_expectingPull` flag), and neither are ShrinkSealNFT packs.
- Holders must use `safeTransferFrom`. A plain `transferFrom` into the vault skips the receiver hook, so the NFT is not staged and cannot be recovered.
- A staged NFT sits in the vault until its depositor seals or withdraws it. Nothing else can move it, and the vault stays adminless with no sweep.

Live Ink fork tests in `test/ShrinkInkFork.t.sol` use real Hardwired QUOTRON #1. They show that approve + `sealPack` reverts at the validator, and that direct push, `sealPack`, `ripSeal`, and `withdrawStagedERC721` all succeed.
