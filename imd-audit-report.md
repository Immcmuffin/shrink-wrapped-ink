# Audit report

> Perform a thorough, read-only smart contract security audit of the Shrink Wrapped ($SHRINK) Foundry protocol targeting Ink L2 (chain ID 57073). Focus on the three core contracts: src/ShrinkPackVault.sol, src/ShrinkSealNFT.sol, and src/ShrinkStreakVault.sol (plus deployment wiring in script/DeployShrinkWrapped.s.sol). Specifically investigate and report any critical, high, medium, low, or informational findings around: (1) non-custodial custody guarantees ensuring zero admin withdrawal paths and that only the current ShrinkSealNFT owner can ever call ripSeal(tokenId); (2) reentrancy risks during sealPack, ripSeal, and claim across arbitrary ERC-721, ERC-1155, and ERC-20 callbacks; (3) fee-on-transfer, rebasing, weird-decimal, and non-standard ERC-20 balance-diff accounting and dust/DoS edge cases; (4) item cap gas bounds on Ink L2 so ripSeal can never run out of gas; (5) ShrinkStreakVault reward accumulator math, day-boundary sync(), rounding/precision loss, transfer streak preservation without double-claiming or reward theft, and front-running fundRewards(); (6) commit-reveal BlindPool fairness, griefing, and fallback reveal randomness risks; and (7) one-time deployer binding between ShrinkPackVault, ShrinkSealNFT, and ShrinkStreakVault.

| | |
|---|---|
| Repository | https://github.com/Immcmuffin/shrink-wrapped-ink.git |
| Commit | `da94ef8c07ca70f9a6b7a8327609998d86791407` |
| Job | `44409cd0-2da7-4a07-9b52-ed949c2fc9ec` |
| Judged | 2026-12-24 17:41 UTC |
| Findings | 1 critical · 2 high · 5 medium · 11 low · 2 info |

Four agents audited the code as it is at `da94ef8`, each in one area (math, permissions, economics, control flow),
and a judge reproduced, merged and ranked what they found, then read the code once more itself. Nothing in the repository was changed or deployed.

## Findings

### 1. Critical: A pack ripped mid-epoch is still paid for that epoch although its weight was removed from the epoch's divisor: the streak vault owes more ETH than it was funded and can be drained

`src/ShrinkStreakVault.sol:225`

```
if (p.ripped && _epochStart(e) >= p.rippedAt) break;
```

ShrinkStreakVault._settle (line 225) and the identical loop in _pendingExtra (line 248). onRip() calls _remove(p) at once (line 285), so when the epoch the rip happened in is closed, _close() prices it as epochRPW[e] = rewards * P / totalWeightAt(end) (lines 199-206) WITHOUT the ripped pack. _settle, however, only stops a ripped pack at the first epoch that STARTS at or after rippedAt, so the rip epoch (start < rippedAt < end) is still paid at epochRPW[e] x _packWeight(p, end) (weight frozen at rippedAt). The numerator counts a weight the divisor does not: the epoch pays r x (W_remaining + W_ripped) / W_remaining > r. The torn-wrapper NFT still satisfies claim()'s ownerOf check, so the excess is really paid, out of other epochs' funding, other holders' unclaimed rewards and credit[]; the last claimers revert with EthTransferFailed. No privilege is needed and it happens with no attacker at all whenever anyone rips in a funded epoch. It is also directly exploitable: a pack can be sealed and ripped in the same block (the items come straight back, the cost is the tier's SHRINK burn), leaves zero weight in the totals, and after the epoch closes claims roughly base / W_remaining of the whole epoch; N such packs claim N times that. Only a rip at exactly the first second of an epoch is handled correctly. Expected invariant: for every closed epoch, sum over packs of rpw x weight <= that epoch's rewards, and sum of all pending <= totalFunded - totalClaimed. Fix, keeping the rest of the design (pick one): (a) stop accrual before any epoch that ends after the rip, in BOTH loops: `if (p.ripped && _epochEnd(e) > p.rippedAt) break;` - this forfeits the rip epoch, a small change from the header comment ('starts before it was ripped') that needs sign-off; I applied exactly this change to a copy of the tree and both tests of the attached proof pass; or (b) keep the documented payout by keeping the ripped pack's frozen weight in the divisor until its rip epoch closes (e.g. rippedWeight[currentEpoch] += finalWeight in onRip, added to w in _close). Reported by all four specialists (economics, math, permissions, flow); merged here.

**Reproduction**

Run on this tree with forge (startTime = 1_800_000_000). (1) At +1h alice and bob each seal one Standard pack (1e18 of an ERC-20) and 1 ETH is sent to fundRewards() (epoch 0). At +2h bob calls ripSeal. At +1d+1h sync() closes epoch 0 with only alice's weight in the divisor. Expected: pendingRewards(alice) + pendingRewards(bob) <= 1 ETH. Actual: 1.980054397098821394 ETH owed against totalFunded = 1 ETH. (2) Drain: alice alone earns epoch 0 (1 ETH funded). In epoch 1 another 1 ETH is funded and bob seals and immediately rips 3 Standard packs in the same block. After epoch 1 closes bob claims for his three ripped packs first; alice's claim() of the ETH pendingRewards reports for her then reverts with EthTransferFailed because the vault only ever held 2 ETH. Expected: alice receives at least epoch 0's 1 ETH. The other specialists' proofs fail the same way on this tree (19.791477787851314598 ETH owed vs 10 ETH funded with one seal-and-rip pack; 10.796099290780141839 ETH owed vs 1 ETH with ten packs ripped in the funded epoch). Proof: forge test --match-path test/scratch/<file> - both tests fail on the current code and pass with fix (a).

**Proof**: a Foundry test that fails on this code and passes once it is fixed.

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "src/ShrinkPackVault.sol";
import {ShrinkStreakVault} from "src/ShrinkStreakVault.sol";

contract T20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// A pack ripped in epoch e is removed from the total weight used to price epoch e, but _settle still pays it
/// epochRPW[e] x its final weight. Payouts for the epoch exceed the epoch's rewards.
contract RipEpochOverpayTest is Test {
    T20 shrink;
    T20 tok;
    ShrinkPackVault vault;
    ShrinkStreakVault streak;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address funder = address(0xF00D);

    uint256 constant T0 = 1_800_000_000;

    function setUp() public {
        vm.warp(T0);
        vm.roll(1_000_000);
        shrink = new T20();
        tok = new T20();
        vault = new ShrinkPackVault(address(shrink));
        streak = new ShrinkStreakVault(address(vault));
        vault.bindStreakVault(address(streak));
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            shrink.mint(users[i], 1_000_000e18);
            tok.mint(users[i], 1_000e18);
            vm.startPrank(users[i]);
            shrink.approve(address(vault), type(uint256).max);
            tok.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        vm.deal(funder, 100 ether);
    }

    function _seal(address who) internal returns (uint256 id) {
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(tok), 0, 1e18);
        vm.prank(who);
        id = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, bytes32(0));
    }

    /// Sum of what packs are owed must never exceed what was funded.
    function test_ripEpoch_owedNeverExceedsFunded() public {
        vm.warp(T0 + 1 hours);
        uint256 a = _seal(alice);
        uint256 b = _seal(bob);
        vm.prank(funder);
        streak.fundRewards{value: 1 ether}();
        vm.warp(T0 + 2 hours);
        vm.prank(bob);
        vault.ripSeal(b); // ripped in the same epoch the rewards were funded in
        vm.warp(T0 + 1 days + 1 hours);
        streak.sync(); // closes epoch 0 with only alice's weight in the denominator
        uint256 owed = streak.pendingRewards(a) + streak.pendingRewards(b);
        assertLe(owed, streak.totalFunded(), "packs are owed more ETH than was ever funded");
    }

    /// Seal-and-rip packs take ETH that belongs to a pack that stayed sealed; the honest claim then reverts.
    function test_ripEpoch_sealAndRipDrainsHonestHolder() public {
        vm.warp(T0 + 1 hours);
        uint256 a = _seal(alice);
        vm.prank(funder);
        streak.fundRewards{value: 1 ether}(); // epoch 0: alice is the only pack
        vm.warp(T0 + 1 days + 1 hours);
        vm.prank(funder);
        streak.fundRewards{value: 1 ether}(); // epoch 1

        uint256[3] memory ids;
        for (uint256 i; i < 3; i++) {
            ids[i] = _seal(bob);
            vm.prank(bob);
            vault.ripSeal(ids[i]); // sealed and ripped in the same block, contents returned
        }
        vm.warp(T0 + 2 days + 1 hours);
        streak.sync();

        for (uint256 i; i < 3; i++) {
            vm.prank(bob);
            try streak.claim(ids[i]) {} catch {}
        }
        uint256 before = alice.balance;
        vm.prank(alice);
        streak.claim(a); // reverts EthTransferFailed on the unfixed code: the vault is short
        assertGe(alice.balance - before, 1 ether - 10, "alice must at least receive epoch 0, which only she earned");
    }
}
```

### 2. High: A blind pool holding more slots than packs sold can never be closed (strict slotCount == packCount): sold packs are unrippable and every deposited slot is locked forever

`src/ShrinkPackVault.sol:299`

```
if (p.slotCount != p.packCount) revert BadPool();
```

closeBlindPool requires exact equality of slotCount and packCount, and once they differ in this direction nothing can bring them back together: addBlindSlot only increases slotCount and there is no way to remove or withdraw a slot; packCount only grows through buyBlindPack, which reverts RevealExpired once block.timestamp > revealDeadline (line 256). The natural flow - the curator stocks the prizes, then sells - ends here whenever the pool has not sold out by the deadline (revealWindow may be as short as 1 hour). The pool then stays open forever: revealBlindPool (line 308) and finalizeBlindPoolFallback (line 321) both require `closed`, so ripSeal of every pack already sold reverts NotRevealed in _assignBlindSlot (line 377). Buyers burned 10,000-50,000 SHRINK for a pack that can never open, and all ERC-20/721/1155 assets in all slots stay in a vault that by design has no rescue path. This contradicts the guarantee that the current seal owner can always rip. Before the deadline the curator's only escape is to buy every unsold pack themself; one second after it there is none. Fix (keeps the design; the draw in _assignBlindSlot already works over n = slotCount): revert only when slotCount < packCount, and give the creator a way to take back the slots left unassigned once assignedCount == packCount (or let the creator remove surplus slots before closing). I applied `if (p.slotCount < p.packCount) revert BadPool();` to a copy of the tree and the attached proof passes. Reported by three specialists; merged.

**Reproduction**

createBlindPool(Standard, keccak256(abi.encode(secret, curator)), 1 hours); the curator calls addBlindSlot twice with [ERC20 tok 100e18] (slotCount = 2); alice calls buyBlindPack (packCount = 1, 10,000 SHRINK burned); warp to revealDeadline + 1 s. Expected: the curator can close, the pool gets a seed, alice's ripSeal returns one 100e18 slot. Actual: buyBlindPack reverts RevealExpired; closeBlindPool reverts BadPool() now and again 400 days / 100,000 blocks later; finalizeBlindPoolFallback and revealBlindPool revert PoolNotClosed; alice's ripSeal reverts NotRevealed; tok.balanceOf(vault) stays 200e18. Proof: forge test --match-path test/scratch/<file> fails with BadPool() on the current code and passes once line 299 only rejects slotCount < packCount.

**Proof**: a Foundry test that fails on this code and passes once it is fixed.

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "src/ShrinkPackVault.sol";
import {ShrinkStreakVault} from "src/ShrinkStreakVault.sol";

contract P2Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// A blind pool that was stocked with more slots than it sold packs by the reveal deadline can never be closed:
/// closeBlindPool demands slotCount == packCount, slots cannot be removed and packs can no longer be bought.
/// The sold pack stays unrippable and every deposited slot stays locked.
contract UndersoldBlindPoolTest is Test {
    P2Token shrink;
    P2Token tok;
    ShrinkPackVault vault;
    ShrinkStreakVault streak;
    address curator = address(0xC0FFEE);
    address alice = address(0xA11CE);

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        shrink = new P2Token();
        tok = new P2Token();
        vault = new ShrinkPackVault(address(shrink));
        streak = new ShrinkStreakVault(address(vault));
        vault.bindStreakVault(address(streak));
        shrink.mint(alice, 1_000_000e18);
        tok.mint(curator, 1_000e18);
        vm.prank(alice);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(curator);
        tok.approve(address(vault), type(uint256).max);
    }

    function test_undersoldPoolCanBeClosedAfterTheDeadline() public {
        bytes32 secret = keccak256("secret");
        vm.startPrank(curator);
        uint256 pid =
            vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(secret, curator)), 1 hours);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(tok), 0, 100e18);
        vault.addBlindSlot(pid, items); // slot 0
        vault.addBlindSlot(pid, items); // slot 1
        vm.stopPrank();

        vm.prank(alice);
        vault.buyBlindPack(pid); // 1 pack sold against 2 slots

        // the reveal deadline passes with one slot unsold
        vm.warp(block.timestamp + 1 hours + 1);
        vm.roll(block.number + 1);

        // On the current code this reverts BadPool() (2 != 1) now and on every later call, so the pool can never
        // be revealed or finalized and alice's pack can never be ripped.
        vm.prank(curator);
        vault.closeBlindPool(pid);
        (,,,,,,,,, bool closed,) = vault.pools(pid);
        assertTrue(closed, "undersold pool must still be closable so that sold packs can open");
    }
}
```

### 3. High: Fallback reveal: the 256-block delay never applies and the seed is the previous block's hash, so any pack holder finalizes in a block of their choice and takes the best slot

`src/ShrinkPackVault.sol:336`

```
return block.number - FALLBACK_DELAY - 1;
```

finalizeBlindPoolFallback is documented (line 84, line 317) as usable only FALLBACK_DELAY = 256 blocks after the reveal deadline. _deadlineBlock() is not tied to the deadline: it returns block.number - 257, so `anchor + FALLBACK_DELAY` is always block.number - 1. The guard on line 325 is therefore `block.number <= block.number - 1`, never true, and the seed on line 326 is always blockhash(block.number - 1) (line 327 is dead code). Two consequences. (1) The fallback is open from the first block after revealDeadline, with no delay. (2) Its seed keccak256(blockhash(block.number - 1), poolId, commitment) is fully known to the caller inside the transaction and changes every block, and the caller chooses the block. Because the next rip's slot is a pure function of the seed (line 382), a pack holder that is a contract calls finalizeBlindPoolFallback + ripSeal atomically and reverts unless it received the slot it wants (slot contents are public through poolSlot()), retrying each block: with n slots it wins the best slot after about n blocks. This needs no block-producer power, contrary to the @dev note on line 318; the other holders are left with the remaining slots. A curator who holds a pack can do it deliberately by not revealing. The fallback can also be forced on an honest curator because sales and reveal share one deadline: buyBlindPack is allowed while block.timestamp <= revealDeadline (line 256) and revealBlindPool only until the same second (line 310); a purchase in the deadline second makes packCount = slotCount + 1, closeBlindPool reverts BadPool, and by the time the curator has added a slot and closed, revealBlindPool reverts RevealExpired. Fix: store a real anchor in the pool (e.g. the block of the first fallback call after the deadline, an 'arm' step, or the block at close), require block.number > anchor + FALLBACK_DELAY, take the seed from blockhash(anchor + FALLBACK_DELAY) - a block that was still in the future when the anchor was fixed - and re-arm instead of substituting blockhash(block.number - 1) when that hash has aged out of the 256-block window; end sales some margin before revealDeadline. A copy of the tree patched that way passes the attached proof. Rated medium by two specialists and high by one; kept as high because the documented guard is dead code and the jackpot goes to an unprivileged caller with certainty. Merged from three reports.

**Reproduction**

Checked with forge on this tree. (a) Delay: pool with 2 slots / 2 packs, closed by the curator, never revealed, revealWindow = 1 hours. At revealDeadline + 1 s and one block later anyone calls finalizeBlindPoolFallback(poolId). Expected: revert RevealNotExpired (255 blocks short of the delay) and pools(poolId).revealed == false. Actual: it succeeds and revealed == true. (b) Grinding: pool with 4 slots (slot 0 = 1e18 of a jackpot token, slots 1-3 = 1 wei of junk); a helper contract holds 1 pack and alice 3; the curator closes and never reveals. In each block after the deadline the helper runs {finalizeBlindPoolFallback(pid); ripSeal(ownPack); require(jackpot balance increased)}. The test also computes seed = keccak256(abi.encode(blockhash(block.number - 1), pid, commitment)) and r = uint256(keccak256(abi.encode(seed, pid, 0))) % 4 beforehand: the call succeeds exactly in the blocks where r == 0. Expected: a 1-in-4 chance. Actual: in 5 of 5 independent pools the helper ends with the jackpot (it won in the 1st, 4th, 1st, 2nd and 11th block after the deadline, and only in blocks where the precomputed r was 0). (c) Forced fallback: buyBlindPack at block.timestamp == revealDeadline, closeBlindPool reverts BadPool; one second later addBlindSlot + closeBlindPool succeed, revealBlindPool reverts RevealExpired, finalizeBlindPoolFallback succeeds in that same second. Proof: forge test --match-path test/scratch/<file> fails on the current code ('fallback seed was fixed 1 block after the deadline').

**Proof**: a Foundry test that fails on this code and passes once it is fixed.

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "src/ShrinkPackVault.sol";
import {ShrinkStreakVault} from "src/ShrinkStreakVault.sol";

contract P3Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// finalizeBlindPoolFallback is documented as usable only FALLBACK_DELAY (256) blocks after the reveal deadline.
/// _deadlineBlock() returns block.number - FALLBACK_DELAY - 1, so the delay check never fires and the seed is
/// blockhash(block.number - 1), a value the caller knows: the fallback is open one block after the deadline.
contract FallbackDelayTest is Test {
    P3Token shrink;
    P3Token tok;
    ShrinkPackVault vault;
    ShrinkStreakVault streak;
    address curator = address(0xC0FFEE);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        shrink = new P3Token();
        tok = new P3Token();
        vault = new ShrinkPackVault(address(shrink));
        streak = new ShrinkStreakVault(address(vault));
        vault.bindStreakVault(address(streak));
        shrink.mint(alice, 1_000_000e18);
        shrink.mint(bob, 1_000_000e18);
        tok.mint(curator, 1_000e18);
        vm.prank(alice);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(curator);
        tok.approve(address(vault), type(uint256).max);
    }

    function test_fallbackIsNotOpenOneBlockAfterTheDeadline() public {
        vm.startPrank(curator);
        uint256 pid = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("secret"), curator)), 1 hours
        );
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(tok), 0, 500e18);
        vault.addBlindSlot(pid, items);
        items[0].amount = 1;
        vault.addBlindSlot(pid, items);
        vm.stopPrank();
        vm.prank(alice);
        vault.buyBlindPack(pid);
        vm.prank(bob);
        vault.buyBlindPack(pid);
        vm.prank(curator);
        vault.closeBlindPool(pid); // closed, never revealed

        // one second and one block after the reveal deadline: 255 blocks short of FALLBACK_DELAY
        vm.warp(block.timestamp + 1 hours + 1);
        vm.roll(block.number + 1);
        try vault.finalizeBlindPoolFallback(pid) {} catch {}
        (,,,,,,,,,, bool revealed) = vault.pools(pid);
        assertFalse(revealed, "fallback seed was fixed 1 block after the deadline, 255 blocks before FALLBACK_DELAY");
    }
}
```

### 4. Medium: buyBlindPack sells packs with no slot behind them, and only the creator can ever make them rippable: a creator who never stocks or never closes locks the buyers' packs forever

`src/ShrinkPackVault.sol:258`

```
cap; // pool size capped by slots added, each slot capped by tier
```

The statement on line 258 is a no-op: buyBlindPack never compares packCount with slotCount, so packs can be bought (SHRINK burned, irreversibly) from a pool with zero slots or fewer slots than packs sold. From then on the buyer depends on the creator twice: addBlindSlot is creator-only and closeBlindPool is creator-only (line 296) and needs slotCount == packCount. The fallback that is meant to protect buyers ('if the curator never reveals, anyone can finalize') begins with `if (!p.closed) revert PoolNotClosed()` (line 321), so it only covers a creator who closes and then goes quiet. A creator who never closes - lost key, lost interest, or deliberate - leaves every pack of the pool unrippable forever together with whatever slots were deposited; there is no refund path. The same missing cap lets any buyer block a close: a purchase that lands before closeBlindPool makes packCount = slotCount + 1 and the close reverts BadPool until the creator deposits another slot (each such purchase costs the buyer one tier burn). Fix: refuse a purchase when packCount >= slotCount (slots first), and let anyone close a pool after revealDeadline when slotCount >= packCount, so sold packs never depend on the creator (pairs with the fix of the strict-equality finding on line 299). Merged from two specialists' reports.

**Reproduction**

createBlindPool(Standard, c, 1 hours) by carol, no addBlindSlot. Alice calls buyBlindPack(pid). Expected: revert (nothing to sell). Actual: succeeds, alice's SHRINK balance drops by 10,000e18. After 400 days and 1,000,000 blocks: finalizeBlindPoolFallback(pid) reverts PoolNotClosed(), alice's ripSeal reverts NotRevealed(), carol's closeBlindPool reverts BadPool() (0 slots, 1 pack). The end state is the same for a fully stocked pool whose creator simply never calls closeBlindPool. Checked with a Foundry test on this tree.

### 5. Medium: Blind slots are drawn per rip, not per pack, from a public seed: every holder can read which slot the next rip receives and rip only when it is the one they want

`src/ShrinkPackVault.sol:382`

```
uint256 r = uint256(keccak256(abi.encode(p.seed, poolId, k))) % remaining;
```

_assignBlindSlot derives the slot from (seed, poolId, k) with k = assignedCount, the number of packs already ripped; tokenId does not enter the draw. Once the pool is revealed, pools(poolId).seed, assignedCount, slotAssigned() and poolSlot() are all public, so anyone can compute (or eth_call ripSeal to learn) which slot the NEXT rip gets, whoever sends it. The pack NFT is therefore not a ticket to a fixed outcome but an option on the next slot in a public queue: a holder who watches assignedCount rips exactly when the next slot is the best remaining one and otherwise waits for someone else to take the bad one; holders who rip without checking get the leftovers. 'True Blind' is not blind after the reveal, even with an honest curator and an unbiased seed. The NatSpec calls this a seeded Fisher-Yates permutation, but a permutation would bind slot to pack; this binds slot to arrival order. It also means one unreleasable slot blocks the whole pool, since the k-th draw resolves to the same slot for every caller (see the all-or-nothing finding). Fix: bind the outcome to the pack at reveal - derive each pack's slot from a seed-keyed permutation of [0, slotCount) evaluated at the pack's index in _poolPacks[poolId] (lazy Fisher-Yates with a swap map, or a format-preserving permutation), so that ripping earlier or later cannot change what a pack opens to. Rated high by one specialist and medium by another; kept as medium (no loss beyond the pool's own fairness; it is a race between informed holders). Merged.

**Reproduction**

Pool by carol: slots [1e18 tok, 2e18 tok, 1e18 jackpot token] (indexes 0,1,2), packs held by alice, bob and carol; closed and revealed with the committed secret. From the same revealed state (forge snapshot): scenario A, alice rips first -> her pack gets slot 1. Scenario B, bob rips first -> bob gets slot 1, then alice rips -> her pack gets slot 2, the jackpot. Expected: alice's pack opens to the same slot in both scenarios. Actual: the slot depends only on the rip order, so alice reads the next draw off-chain and lets bob take slot 1 first. Checked with a Foundry test on this tree.

### 6. Medium: The curator knows the secret and chooses the reveal block, so the curator chooses the seed: reveal + rip can be done atomically and retried until the curator's own pack wins

`src/ShrinkPackVault.sol:312`

```
p.seed = keccak256(abi.encode(secret, poolId, block.prevrandao));
```

The reveal seed is keccak256(secret, poolId, block.prevrandao). Only the curator knows `secret`, only the curator may call revealBlindPool, and they may do so in any block between close and revealDeadline (1 hour to 30 days). Each candidate block gives a different seed that the curator can evaluate before committing to it. p.creator may be a contract and buyBlindPack does not stop the creator from buying packs in their own pool, so no prediction is needed: the creator contract calls revealBlindPool then ripSeal on its own pack and reverts unless it received the slot it wants; the reveal is rolled back with it and retried in the next block. On an OP-Stack chain such as Ink, block.prevrandao is the L1 origin's RANDAO value, public before the L2 transaction is sent and constant across the L2 blocks of that origin, so the same choice can be made off-chain by timing a plain reveal. A curator can therefore sell packs against a headline slot and keep that slot; if no value is favourable they can withhold the reveal and use the fallback path (separate finding). The commitment binds the secret but not the entropy the curator contributes by choosing when to reveal, and it does not bind slot contents either (slots can be added after packs are sold). Fix (keeps commit-reveal): fix the entropy before the curator can react to it - at closeBlindPool record a future block number and derive seed = keccak256(secret, poolId, blockhash(thatBlock)) so the curator's only choice is reveal-or-not, seed the fallback from the same pre-committed block, and draw per pack rather than per rip. Merged from three specialists' reports.

**Reproduction**

The creator is a contract that holds 1 pack; 8 slots (slot 0 = 1e18 jackpot token, 7 slots of 1 wei junk); alice holds the other 7 packs; the pool is closed. In each block i (prevrandao set to keccak256('randao', i) with vm.prevrandao) the creator contract runs {revealBlindPool(pid, secret); ripSeal(ownPack); require(jackpot balance increased)}. Expected: a 1-in-8 chance for the creator's pack. Actual: the 12th block succeeds and the creator contract holds the jackpot (balance up by exactly 1e18); the earlier 11 attempts reverted and left the pool unrevealed. Checked with a Foundry test on this tree.

### 7. Medium: ripSeal is all-or-nothing: one item whose token refuses or cannot make the transfer locks every other asset in the pack, so poisoned packs can be sold and held to ransom

`src/ShrinkPackVault.sol:366`

```
_release(items[i], msg.sender);
```

ripSeal releases every stored item in one loop and any failing transfer reverts the whole rip (TransferFailed or the bubbled revert), including the blind-slot assignment made just before; there is no per-item release and no way to skip an item. _deposit accepts any contract as a token, so the token contract of the least trustworthy item decides whether, and for whom, the pack opens. The tier caps (4/8/12) bound the number of items, not the gas or behaviour of each transfer, so the brief's goal that the owner's ripSeal can always complete does not hold. Failing states: (a) malicious sealer or curator: a valuable NFT is sealed together with 1 unit of the sealer's own ERC-20, whose transfer() is switched to revert (or to burn all gas) when called by the vault after the pack is sold; contentsOf() and the 'Factory Sealed' metadata truthfully show the NFT, but the buyer can never rip it unless the sealer is paid to flip the switch. In a blind pool the same token in one slot stops every later rip once the draw reaches that slot, because the k-th draw resolves to the same slot for every caller, and a token that only transfers to the curator makes that slot deliverable to the curator alone. (b) honest tokens: a paused token, a blocklisting token (USDC-style) that blocks the vault or the pack owner, or a rebasing token whose vault balance fell below the recorded amount, takes the pack's other items down with it. The custody guarantee 'only the current owner can rip' holds; 'the current owner can rip' does not. Fix (keeps the one-call rip for normal packs): mark the pack ripped and assign its slot, then add a per-item path - e.g. releaseItems(tokenId, indexes) for the ripper with a released flag per item - so everything that does transfer can be taken out and a failed item stays claimable. Do not swallow failures with try/catch on forwarded gas unless running short of gas reverts: a skipped item must remain claimable. Merged from three specialists' reports.

**Reproduction**

TRAP is an ERC-20 whose transfer() reverts when msg.sender is a configured address. Bob seals [ {ERC721, COLL, 7, 1}, {ERC20, TRAP, 0, 1} ] with sealPack(Standard, OpenContents, ...), transfers the pack NFT to alice (the sale), then calls TRAP.arm(vault). Alice calls ripSeal(id). Expected: the current owner receives COLL #7. Actual: the loop releases COLL #7, TRAP.transfer reverts, the whole call reverts with TransferFailed(); seals(id).isRipped stays false and COLL.ownerOf(7) is still the vault, for as long as bob keeps the gate set. Checked with a Foundry test on this tree.

### 8. Medium: Unclaimed rewards of a ripped pack are not settled to the seller when the souvenir NFT is transferred: the new owner claims them

`src/ShrinkStreakVault.sol:294`

```
if (!p.registered || p.ripped) return;
```

Branch asymmetry in onPackTransfer. For a sealed pack the hook settles and moves p.accrued to credit[from] ('Settle streak rewards to the seller', ShrinkSealNFT line 133). For a ripped pack it returns before doing either. But a ripped pack normally still carries rewards: onRip only moves the closed epochs into packs[id].accrued (line 283) and pays nothing out, and claim() authorises on the current ownerOf(tokenId) alone (line 331). So when the torn-wrapper souvenir is sold or given away, every wei the ripper earned and has not yet claimed goes to the recipient. Nothing in ripSeal tells the owner to claim first. Expected: rewards earned while X held the pack go to X, as for sealed packs. Fix: return early only for `!p.registered`; for ripped packs still run _close/_settle and move p.accrued to credit[from] (I applied this to a copy of the tree and the attached proof passes), or credit the ripper inside onRip. Reported by three specialists (medium, medium, part of a low); merged.

**Reproduction**

startTime T0. At T0+1h alice seals a Standard pack and 4 ETH is funded (epoch 0, alice holds the only pack). At T0+3d alice calls ripSeal(id): pendingRewards(id) = 3.999999999999999999 ETH. Alice transfers the souvenir to bob with transferFrom. Expected: credit[alice] = 3.999999999999999999 ETH and nothing pending on the token. Actual: credit[alice] = 0, pendingRewards(id) is unchanged and bob's claim(id) pays him 3.999999999999999999 ETH. Proof: forge test --match-path test/scratch/<file> fails on the current code with "seller's rewards travelled with the souvenir: 3999999999999999999 != 0".

**Proof**: a Foundry test that fails on this code and passes once it is fixed.

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "src/ShrinkStreakVault.sol";

contract P4Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// onPackTransfer returns early for a ripped pack, so rewards the ripper earned and has not claimed stay on the
/// tokenId and are claimed by whoever receives the souvenir, instead of being credited to the seller.
contract RippedSouvenirTransferTest is Test {
    P4Token shrink;
    P4Token tok;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address funder = address(0xF00D);
    uint256 constant T0 = 1_800_000_000;

    function setUp() public {
        vm.warp(T0);
        vm.roll(1_000_000);
        shrink = new P4Token();
        tok = new P4Token();
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        streak = new ShrinkStreakVault(address(vault));
        vault.bindStreakVault(address(streak));
        shrink.mint(alice, 1_000_000e18);
        tok.mint(alice, 1_000e18);
        vm.startPrank(alice);
        shrink.approve(address(vault), type(uint256).max);
        tok.approve(address(vault), type(uint256).max);
        vm.stopPrank();
        vm.deal(funder, 100 ether);
    }

    function test_sellerKeepsRewardsOfRippedPackOnTransfer() public {
        vm.warp(T0 + 1 hours);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(tok), 0, 1e18);
        vm.prank(alice);
        uint256 id =
            vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, bytes32(0));
        vm.prank(funder);
        streak.fundRewards{value: 4 ether}(); // epoch 0, alice holds the only pack

        vm.warp(T0 + 3 days); // epochs 0..2 closed; the rip epoch has no funding
        vm.prank(alice);
        vault.ripSeal(id);

        // everything alice has earned and not yet withdrawn
        uint256 aliceDue = streak.pendingRewards(id) + streak.credit(alice);
        assertGt(aliceDue, 3.99 ether, "alice earned epoch 0");

        vm.prank(alice);
        nft.transferFrom(alice, bob, id); // souvenir changes hands

        assertEq(streak.pendingRewards(id), 0, "seller's rewards travelled with the souvenir");
        assertEq(streak.credit(alice), aliceDue, "seller must be credited what she earned before the transfer");
    }
}
```

### 9. Low: A transfer settles at most 400 epochs to the seller: on a pack left unclaimed for longer, the rest of the seller's rewards pass to the buyer

`src/ShrinkStreakVault.sol:224`

```
while (e < limit && steps < MAX_STEPS) {
```

_settle stops after MAX_STEPS = 400 epochs and leaves the remainder 'for the next call'. That is safe for claim() and onRip (the same owner calls again), but onPackTransfer (lines 296-301) calls it once and credits `from` only with what that one pass accrued, leaving p.nextEpoch 400 epochs further on. Epochs past that are still unsettled when ownership changes and are paid to the buyer on their first claim. Holding a sealed pack untouched for more than 400 days is exactly what the Mint-in-Box streak rewards, so the state is reachable by the most loyal holders. Fix: in onPackTransfer loop _settle until p.nextEpoch == closedEpochs before crediting `from` (the 400-epoch pass measured about 1.6M gas), or revert the transfer while epochs remain and expose a permissionless settle(tokenId). Reported by all four specialists; merged.

**Reproduction**

Alice seals at T0+1h and 1 ETH is funded in epoch 0; sync() is called at days 100, 200, 300, 400; 1 ETH more is funded at T0+450d+1h (epoch 450); at T0+500d+10s alice transfers the pack to bob (pack nextEpoch = 0, closedEpochs = 500). Expected: credit[alice] is about 2 ETH and nothing is pending for bob. Actual: credit[alice] = 0.999999999999999999 ETH (epochs 0-399 only), pendingRewards(id) = 0.999999999999999999 ETH and bob's claim(id) pays him that amount. The transfer used 1,637,020 gas. Checked with a Foundry test on this tree.

### 10. Low: Epoch rewards are split by weight at the epoch end only: a pack sealed one second before the boundary (or the first pack after an empty period, or the buyer of a pack transferred just before the close

`src/ShrinkStreakVault.sol:268`

```
p.nextEpoch = uint64(_epochOf(block.timestamp));
```

onSeal makes a new pack eligible for the epoch it is sealed in, and _close/_settle split an epoch's rewards by weight at the epoch END only (lines 199, 229); time held inside the epoch does not count, and rewards of epochs with zero weight are carried to the next epoch that has any. This is the fundRewards() front-running exposure the brief asks about, and it needs no front-running: funding is public the moment it lands, so anyone can seal at any time before the epoch boundary, even one second before, be paid as if sealed for the whole day, and rip at the first second of the next epoch to get the items back. The only cost is the tier's SHRINK burn; long-term holders are diluted (their defence is the 3x streak ceiling at best). The same snapshot rule gives 100% of any carried balance to the first pack sealed after an empty period, and gives a whole epoch's reward to the buyer of a pack transferred just before the close (onPackTransfer settles closed epochs only). The header comment describes the accumulator this way, so this is a design property to confirm rather than a coding error. Fixes that keep the model need an economics decision: make a pack eligible from the first epoch that starts after it was sealed (nextEpoch = current + 1 and add it to the totals from that epoch), or weight the seal epoch by the fraction of it the pack was sealed for; alternatively stream each funding over the following epoch instead of crediting the epoch in progress. Merged from three specialists' reports (plus the transfer-timing report).

**Reproduction**

(a) Alice seals a Standard pack at T0+1s and 1 ETH is funded in epoch 0. Bob seals a Standard pack at T0+1d-1s and rips at T0+1d. Expected: bob earns about 1/86400 of the epoch. Actual: pendingRewards(alice) = 0.505494378306878306 ETH, pendingRewards(bob) = 0.494505621693121692 ETH. (b) 5 ETH is funded at T0+1s with no packs; bob seals the first pack at T0+10d-1s and rips one second later: pendingRewards(bob) = 4.999999999999999999 ETH. (c) Alice seals at T0; 1 ETH is funded at T0+1d+10s; alice transfers the pack to bob at T0+2d-1s; sync() at T0+2d+1s: credit[alice] = 0, pendingRewards for bob = 0.999999999999999999 ETH. Checked with Foundry tests on this tree.

### 11. Low: Rebasing or balance-changing ERC-20 items are released as fixed recorded amounts from a balance shared by all packs: after a negative rebase the first rips take other packs' tokens and the last pack c

`src/ShrinkPackVault.sol:456`

```
_safeTransfer(it.token, to, it.amount);
```

_deposit records the balance difference `received`, which handles fee-on-transfer tokens on the way in (checked: a 1% fee token is recorded and released at the received amount). Release, however, sends the fixed recorded amount out of one pooled balance shared by every pack and blind slot holding the same token. If the vault's balance of that token later falls below the sum of recorded amounts - a negative rebase (AMPL-style contraction, stETH-style slashing or share rounding) or an admin burn - packs ripped first receive their full recorded amounts at the others' expense and the last pack's ripSeal reverts TransferFailed, which also locks every other item in that pack (all-or-nothing rip). Positive rebases and tokens sent to the vault directly are locked forever because there is no sweep path; that is by design but should be documented. Also note contentHash for OpenContents is the hash of the requested items, so for a fee-on-transfer token it does not match contentsOf(). Fix: track ERC-20 items as shares of the vault's balance of that token (shares = received x totalShares / balanceBefore) and release pro rata, or at minimum release min(recorded amount, current balance) so the rip cannot be locked; otherwise document that rebasing tokens are unsupported.

**Reproduction**

R is a rebasing ERC-20 (balance = shares x index). Alice and bob each seal a Standard pack with 100e18 R: R.balanceOf(vault) = 200e18. R.setIndex(0.9e18) (-10% rebase): the vault holds 180e18. Alice rips and receives 99.999999999999999999e18 R; the vault is left with 80e18. Bob calls ripSeal. Expected: bob receives his pro-rata 90e18 (and alice 90e18). Actual: bob's ripSeal reverts TransferFailed() on every call, so his pack is locked. Checked with a Foundry test on this tree.

### 12. Low: An ERC-721 passed with kind = ERC20 is accepted (shared transferFrom selector, balance diff = 1) and can never be released; with a legacy NFT that also has transfer(to, tokenId) it releases another pa

`src/ShrinkPackVault.sol:441`

```
_safeTransferFrom(it.token, msg.sender, address(this), it.amount);
```

_deposit trusts the caller's `kind`. The ERC20 branch calls selector 0x23b872dd transferFrom(from, to, amount), which is also ERC-721 transferFrom(from, to, tokenId), then accepts the item if balanceOf(vault) rose by a non-zero amount. For an ERC-721 with amount = tokenId the NFT moves into the vault, the balance diff is 1, and the item is stored as {ERC20, collection, amount: 1}. _release then calls transfer(to, 1) (0xa9059cbb), which ERC-721 does not implement, so ripSeal reverts TransferFailed for the whole pack: the NFT and every other item sealed with it are locked forever. A sealer who mislabels an NFT (front end or script error) loses the pack; a buyer sees real assets in contentsOf() and cannot open it; in a blind pool one such slot stops every later rip once the draw reaches it. Worse for pre-ERC-721 style NFTs that expose both transferFrom(from, to, tokenId) and transfer(to, tokenId) (CryptoKitties-style): every deposit is recorded as amount 1 and released as transfer(to, 1), i.e. as token id 1, so a pack that deposited some other id rips out token #1 if the vault holds it for another pack. Fix: in the ERC20 branch reject tokens that answer supportsInterface(0x80ac58cd) with true and require received <= it.amount; for kind = ERC721 check ownerOf(id) == address(this) after the transfer. A per-item release (see the all-or-nothing finding) would contain the damage to the one item. Merged from two specialists' reports; the legacy-NFT variant is mine.

**Reproduction**

(1) Alice owns token 7 of a standard ERC-721 `art` approved to the vault and calls sealPack(Standard, OpenContents, [ {ERC20, tok, 0, 500e18}, {ERC20, art, 0, 7} ], 0). Expected: revert BadItem. Actual: succeeds, art.ownerOf(7) == vault, contentsOf shows {kind ERC20, art, amount 1}; ripSeal(id) reverts TransferFailed() on every call, so token 7 and the 500e18 tok are locked. (2) LegacyNFT has transferFrom and transfer(to, tokenId). Bob seals [{ERC20, legacy, 0, 1}] (his token #1), alice seals [{ERC20, legacy, 0, 777}] (her token #777); both are recorded with amount 1. Alice rips: she receives legacy #1 (bob's), #777 stays in the vault, and bob's ripSeal reverts TransferFailed(). Checked with Foundry tests on this tree.

### 13. Low: ERC-721 and ERC-1155 deposits are recorded without checking that anything arrived: a token contract with a permissive fallback yields phantom pack contents

`src/ShrinkPackVault.sol:429`

```
_call(it.token, abi.encodeWithSelector(0x42842e0e, msg.sender, address(this), it.id)); // safeTransferFrom
```

For ERC721 and ERC1155 items _deposit only requires the low-level call to succeed and then records the item (received = 1 or it.amount); unlike the ERC-20 branch there is no before/after check. Any contract whose fallback accepts unknown selectors therefore 'deposits' successfully without moving anything - WETH9-style wrappers (the fallback is deposit()), many proxies and wallets. The pack's contentsOf(), ItemWrapped events and contentHash then list an item the vault does not hold, e.g. {ERC721, WETH, id: 1e18, amount: 1}, which a pack viewer can render as an asset. The rip later 'releases' it through the same fallback, so nothing fails and the buyer of the sealed pack receives nothing for that item. No other pack's assets are at risk. (Not checked against a live Ink token; the mock below shows the mechanism.) Fix: after an ERC-721 deposit require ownerOf(id) == address(this) by staticcall; for ERC-1155 measure balanceOf(address(this), id) before and after and store the difference, as the ERC-20 branch does.

**Reproduction**

Phantom is a contract with only `fallback() external payable {}`. Alice calls sealPack(Standard, OpenContents, [ {ERC721, Phantom, 1e18, 1}, {ERC1155, Phantom, 5, 1000} ], 0). Expected: revert, nothing was transferred to the vault. Actual: the pack is minted, 10,000 SHRINK is burned, contentsOf(id) lists both items; ripSeal later succeeds and delivers nothing. Checked with a Foundry test on this tree.

### 14. Low: The blind-slot draw scans every slot of the pool and pool size is uncapped: at about 2,420 gas per slot a rip in a pool of more than roughly 12,400 slots no longer fits in an Ink block

`src/ShrinkPackVault.sol:385`

```
for (uint256 i; i < n; ++i) {
```

The tier item caps bound the release loop (at most 12 items), but _assignBlindSlot walks _slotAssigned[poolId][i] from index 0 until it reaches the r-th unassigned slot, one cold storage read per index, and nothing limits slotCount / packCount below 2^32 - 1 (the `cap;` statement on line 258 is a no-op). Measured here: about 2,420 gas per slot walked. The Ink block gas limit is 30,000,000 (eth_getBlockByNumber latest on https://rpc-gel.inkonchain.com, block 64635392), so a draw that lands near the end of a pool of more than about 12,400 slots cannot be executed. Because the k-th draw is the same for every caller, the pool is then stuck at that draw for all remaining packs and their contents stay locked. Reaching that size takes 12,400 purchases (124 million SHRINK burned at the Standard tier), hence low. Fix: cap packs/slots per pool at a size whose worst-case scan fits comfortably (a few thousand at most), or replace the walk with an O(1) lazy Fisher-Yates swap map. Merged from three specialists' reports.

**Reproduction**

Measured with a Foundry test on this tree: 300-slot Standard pool, closed and revealed, vault storage made cold before each rip (vm.cool). ripSeal cost 350,007 gas when the draw landed on slot 37 and 713,240 gas on slot 187: (713,240 - 350,007) / 150 = 2,421 gas per scanned slot. Extrapolated, not executed: a pool with 13,000 slots and packs whose first draw keccak256(seed, poolId, 0) % 13000 lands at index 12,900 needs about 12,900 x 2,421 = 31.2M gas for the scan alone, above the 30,000,000 block limit. Expected: ripSeal gas bounded independently of pool size. Actual: every ripSeal for that pool fails the same way, since assignedCount never advances.

### 15. Low: closeBlindPool is not nonReentrant: the curator's token callback can close the pool in the middle of addBlindSlot, leaving a closed pool with more slots than packs

`src/ShrinkPackVault.sol:294`

```
function closeBlindPool(uint256 poolId) external {
```

addBlindSlot checks `p.closed` first, pushes the slot, calls out to the item tokens in _deposit and only then executes `p.slotCount += 1` (line 289). closeBlindPool, revealBlindPool, finalizeBlindPoolFallback and createBlindPool do not take the vault's lock, so a token contract controlled by the curator can call closeBlindPool from inside transferFrom while slotCount still equals packCount. The close succeeds, then addBlindSlot finishes and increments slotCount on a pool that is already closed. The invariant stated on closeBlindPool ('exactly one slot per pack sold, so every pack opens to real contents') no longer holds: _assignBlindSlot draws over n = slotCount, so a pack can land on the smuggled slot (1 unit of the curator's own token) while a real slot is never assigned and its assets stay in the vault forever. The curator can also reveal in the same callback, i.e. append a slot after the seed is fixed. Apart from this, sealPack, buyBlindPack, addBlindSlot and ripSeal share one lock and claim/withdrawCredit have their own; I found no other reentrant path through ERC-721/1155/20 callbacks. Fix: put nonReentrant on closeBlindPool, revealBlindPool and finalizeBlindPoolFallback, or increment slotCount before the external calls and re-check !p.closed after _deposit.

**Reproduction**

Curator contract C (also an ERC-20-shaped token) creates a Standard pool; alice buys 1 pack; C adds one real slot (100e18 tok): slotCount = packCount = 1. C calls addBlindSlot(pool, [{ERC20, token: C, id: 0, amount: 1}]) where C.transferFrom raises C.balanceOf(vault) by 1 and calls vault.closeBlindPool(pool). Expected: the reentrant close reverts, or the slot is rejected because the pool is closed. Actual: pools(pool) = {closed: true, packCount: 1, slotCount: 2}. Checked with a Foundry test on this tree.

### 16. Low: A pack NFT sent to the vault with plain transferFrom is accepted and its contents can never be released

`src/ShrinkSealNFT.sol:121`

```
if (to == address(0)) revert ZeroAddress();
```

The vault shows the intent to refuse its own pack NFT: onERC721Received reverts BadItem when msg.sender is the NFT (ShrinkPackVault line 491) and _deposit rejects it as an item (line 425). Both guards sit on the safe-transfer path only. _transfer checks nothing but the zero address, so a plain transferFrom to the vault (or to the NFT contract or the streak vault) succeeds. ripSeal requires msg.sender == ownerOf(tokenId) and none of those contracts can call it, so the pack's contents are locked for good. Fix: in _transfer revert when `to` is the vault, the NFT itself or the bound streak vault.

**Reproduction**

Alice seals pack 1, then calls nft.transferFrom(alice, address(vault), 1). Expected: revert, as safeTransferFrom to the vault does (UnsafeRecipient). Actual: succeeds, nft.ownerOf(1) == vault; ripSeal(1) from alice reverts NotOwner() and no address can ever rip it. Checked with a Foundry test on this tree.

### 17. Low: After more than 400 unclosed epochs, _close lets a newly sealed pack into the weight of epochs that ended before it existed: carried rewards are assigned to an epoch nobody can claim

`src/ShrinkStreakVault.sol:196`

```
while (e < target && steps < MAX_STEPS) {
```

_close closes at most MAX_STEPS = 400 epochs per call. onSeal calls _close once and then adds the new pack to uncBase/uncBaseTime even if closedEpochs is still behind. The remaining old epochs are closed later with totalWeightAt(end) > 0 (growth is clamped to 0 because end < sealedAt, so w = base), so any carry is converted into epochRPW for an epoch that ended before the pack was sealed. The pack's nextEpoch starts at its seal epoch, so nobody can ever settle that epoch and the ETH is unrecoverable in an adminless contract. The same lag makes onRip remove a pack while epochs it will still be paid for are unclosed (the rip-epoch defect, widened). The header says totals are exact because every state-changing call processes maturity up to now; with the step cap that is not true. It needs 400 days without any call to the streak vault, hence low. Fix: after _close in onSeal/onRip/onPackTransfer require closedEpochs == _epochOf(block.timestamp) (revert so the caller runs sync() first), or loop _close until it has caught up.

**Reproduction**

1 ETH is funded at T0+1h while no pack exists. No call reaches the streak vault for 450 days. Alice seals the first pack at T0+450d: _close closes epochs 0..399 (closedEpochs = 400, carry = 1 ETH), then the pack is added. At T0+451d sync() closes epoch 400 with w = 1e18: epochRPW[400] = 1e36 and carry = 0. Expected: alice's pack, the only one, eventually receives the 1 ETH. Actual at T0+600d after further sync() calls: pendingRewards(id) = 0, carry = 0, vault balance = 1 ETH that no one can claim. Checked with a Foundry test on this tree.

### 18. Low: Day-granular maturity counts a pack as fully capped up to a day early: total weight is overstated and part of that epoch's reward is never distributed

`src/ShrinkStreakVault.sol:198`

```
_matureThrough(end / 1 days);
```

Maturity buckets are keyed by UTC day (sealedAt / 1 days) and a whole bucket is moved to capBase (3 x base) as soon as day sealDay + 90 is processed, while epochs are offset by startTime and a pack's own weight only reaches 3 x base at sealedAt + 90 days exactly. For the epoch whose end falls on day sealDay + 90 but before sealedAt + 90 days, totalWeightAt(end) uses 3 x base for the pack while _packWeight(p, end) is base x (1 + 2 x elapsed / 90 days) < 3 x base. The divisor is larger than the sum of numerators (up to 2/90 of base per pack), so that share of the epoch's reward is paid to nobody and, with no admin, stays in the contract forever. The direction is safe for solvency (it never over-pays); I checked the other rounding paths (per-pack floor vs summed floor, tier 1.5 base) and they also round in the vault's favour, leaving wei-level dust per epoch. Fix: mature per pack at its exact time rather than per day, e.g. key buckets on the first epoch end at which the pack is capped, or correct w at close by the bucket's exact contribution when end < sealedAt + CAP.

**Reproduction**

startTime = 1_800_000_000 (08:00 UTC). One Standard pack is sealed at T0+12h (20:00 UTC, day D). 1 ETH is funded at T0+89d+1h (epoch 89, which ends at T0+90d = 08:00 UTC on day D+90, 89.5 days after the seal). sync() at T0+90d+1s. Expected: the sole pack receives the whole 1 ETH. Actual: totalWeightAt(end) = 3000000000000000000 but weightAt(pack, end) = 2988888888888888888; pendingRewards = 0.996296296296296295 ETH; after the claim 0.003703703703703705 ETH remains in the vault with carry = 0. Checked with a Foundry test on this tree.

### 19. Low: A pack can be ripped and then sold as if sealed: the same tokenId, with its approvals intact, keeps trading after its contents are gone

`src/ShrinkPackVault.sol:342`

```
function ripSeal(uint256 tokenId) external nonReentrant {
```

Ownership of the seal NFT is the only claim on the contents, and marketplaces settle on (collection, tokenId). ripSeal empties the pack but leaves the same tokenId with the same owner, freely transferable and with every existing approval intact (ShrinkSealNFT._transfer has no notion of ripped state; onPackTransfer returns early for ripped packs). An owner can call ripSeal and, in the same transaction or the next, accept a standing item or collection offer, or let an already-signed order fill: the buyer pays the sealed-pack price and receives a Torn Wrapper souvenir. Nothing on-chain lets an order condition on seals(tokenId).isRipped and the rip needs no delay; contentsOf() even keeps listing the released items after the rip. No front-running is needed for the standing-offer form. Fix needs a scope decision; options that keep the design: clear the token approval and block transfers of the token for a short period after the rip (or make the rip two-step with the pending state shown in tokenURI) so rip + sell cannot be atomic, and document that offers should go through a wrapper that checks isRipped.

**Reproduction**

Alice seals pack id and calls nft.approve(bob, id) (stand-in for a marketplace operator). Alice calls vault.ripSeal(id) and receives the contents. Expected: an approval or order made for a sealed pack cannot move an emptied one. Actual: nft.getApproved(id) is still bob; bob's nft.transferFrom(alice, carol, id) succeeds and carol owns tokenId id with seals(id).isRipped == true; contentsOf(id) still returns the (already paid out) item. Checked with a Foundry test on this tree.

### 20. Info: Trust assumption: until binding, the deployer alone chooses the contract that can veto every rip and every pack transfer; the only check is the candidate's own packVault() answer

`src/ShrinkPackVault.sol:169`

```
if (!ok || ret.length < 32 || abi.decode(ret, (address)) != address(this)) revert StreakMismatch();
```

bindStreakVault is correctly restricted to the deploying address, callable once, and sealing/pool creation revert StreakNotBound until it has run, so there is no window for an outsider and no user assets are in the vault before binding (checked: a non-binder gets NotBinder, a second bind gets AlreadyBound). What it verifies is only that the candidate returns this vault from packVault(), which any contract can do. Whatever is bound is called on every ripSeal (onRip, line 351) and on every NFT transfer (onPackTransfer, ShrinkSealNFT line 135), so a bound contract that reverts there freezes all sealed assets and all pack transfers; it cannot move assets out. With the canonical ShrinkStreakVault I found no admin withdrawal path in any of the three contracts and ripSeal is gated on nft.ownerOf(tokenId) == msg.sender only (approved operators cannot rip). The 'adminless' claim therefore rests on which code the deployer binds in script/DeployShrinkWrapped.s.sol, which sends three separate transactions from one sender (vault, streak vault, bind); between the first and the third the vault is unusable but not exploitable. Also note binder = msg.sender of the constructor: deploying the vault through a CREATE2 factory would make the factory the binder and leave the vault permanently unbound. Open item for launch: verify on-chain that streakVault() holds the audited ShrinkStreakVault code before anyone seals. Hardening that keeps the design: have the vault deploy the streak vault in its constructor as it does the NFT, or compare sv.codehash with an expected value and require sv.sealNFT() == address(nft). Merged from three specialists' reports.

**Reproduction**

The deployer deploys a fresh ShrinkPackVault and binds Evil { packVault() returns the vault; onSeal does nothing; onRip and onPackTransfer require(open) }. Expected by a reader of '100% adminless': nobody can stop the owner's ripSeal. Actual: bindStreakVault passes its only check, sealPack works, and after Evil.setOpen(false) alice's ripSeal and nft.transferFrom both revert for as long as the flag stays off. Checked with a Foundry test on this tree.

### 21. Info: LightMystery packs are not hidden and their commitment is never checked

`src/ShrinkPackVault.sol:218`

```
bytes32 h = mode == PackMode.LightMystery ? commitment : keccak256(abi.encode(items));
```

For PackMode.LightMystery sealPack stores the caller's `commitment` as contentHash instead of the hash of the items, but the items are written to _contents[tokenId] in the same call, returned by the public contentsOf(tokenId) from that block on, and emitted one by one in ItemWrapped. The NatSpec of contentsOf only excepts TrueBlind packs. The commitment is never opened or compared with anything at rip time, so it can be any non-zero value and proves nothing about the contents. Buyers and integrators should not treat LightMystery as concealed or committed. Fix is a product decision: document that LightMystery is a display hint only, or verify keccak256(abi.encode(items, salt)) == commitment at seal or rip time.

**Reproduction**

Alice calls sealPack(Standard, LightMystery, [{ERC20, tok, 0, 100e18}], bytes32(uint256(1))). Expected for a 'mystery' pack: contents not readable before the rip, and the stored hash bound to the contents. Actual: contentsOf(id) returns [{ERC20, tok, 0, 100e18}] immediately and seals(id).contentHash == 0x...01, unrelated to the items. Checked with a Foundry test on this tree.

---

Judge's submission `a540c793deca286c070b377e2facb95fa14010ff8f9b90b6bc07801648ef2f32`, accepted on the IdentityMD network. Acceptance means the report met the job's checks;
it is not a guarantee that the code has no other defects.
