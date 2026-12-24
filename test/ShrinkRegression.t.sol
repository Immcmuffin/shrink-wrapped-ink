// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {ShrinkFeeRouter} from "../src/ShrinkFeeRouter.sol";
import {MockERC20, MockERC721, MockERC1155} from "./mocks/Mocks.sol";
import {
    PhantomToken,
    ERC721AsERC20,
    SwitchERC20,
    CloseOnCallback,
    CallbackERC20,
    MockHardwiredQUOTRON
} from "./mocks/RegressionMocks.sol";

/// @notice Regression tests for the IMD audit (commit da94ef8) plus QUOTRONS ecosystem integration.
contract ShrinkRegressionTest is Test {
    MockERC20 shrink;
    MockERC20 tok;
    MockERC721 n721;
    MockERC1155 n1155;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;

    address curatorAdmin = address(0xAD311);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);
    address dave = address(0xDA7E);

    address constant HQ = 0x69b56842c64bBEAa58A7B7659761059E34147Be1;
    address constant TEMPLARS = 0x46625E7de9894D83fca49E79cB53B5C25550cE99;
    address constant PRTSCN = 0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        shrink = new MockERC20();
        tok = new MockERC20();
        n721 = new MockERC721();
        n1155 = new MockERC1155();
        _deploy(false, new address[](0));
    }

    function _deploy(bool requireEligible, address[] memory list) internal {
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        streak = new ShrinkStreakVault(address(vault), curatorAdmin, requireEligible, list);
        vault.bindStreakVault(address(streak));
        address[4] memory users = [alice, bob, carol, dave];
        for (uint256 i; i < 4; i++) {
            shrink.mint(users[i], 100_000_000e18);
            tok.mint(users[i], 1_000_000e18);
            vm.startPrank(users[i]);
            shrink.approve(address(vault), type(uint256).max);
            tok.approve(address(vault), type(uint256).max);
            n721.setApprovalForAll(address(vault), true);
            n1155.setApprovalForAll(address(vault), true);
            vm.stopPrank();
        }
    }

    // ------------------------------------------------------------ helpers

    function _erc20(address token, uint256 amt) internal pure returns (ShrinkPackVault.Item memory) {
        return ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, token, 0, amt);
    }

    function _one(address token, uint256 amt) internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = _erc20(token, amt);
    }

    function _seal(address who, ShrinkPackVault.Item[] memory items) internal returns (uint256 id) {
        vm.prank(who);
        id = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
    }

    function _std(address who) internal returns (uint256) {
        return _seal(who, _one(address(tok), 100e18));
    }

    function _fund(uint256 amt) internal {
        vm.deal(address(this), address(this).balance + amt);
        streak.fundRewards{value: amt}();
    }

    function _ripped(uint256 id) internal view returns (bool r) {
        (,,,,,, r,,,) = vault.seals(id);
    }

    function _pool(bytes32 secret, uint64 window) internal returns (uint256 poolId) {
        vm.prank(carol);
        poolId = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(secret, carol)), window);
    }

    function _slot(uint256 poolId, uint256 amt) internal {
        vm.prank(carol);
        vault.addBlindSlot(poolId, _one(address(tok), amt));
    }

    function _buy(uint256 poolId, address who) internal returns (uint256) {
        if (!vault.salesOpen(poolId)) {
            vm.prank(carol);
            vault.openSales(poolId);
        }
        vm.prank(who);
        return vault.buyBlindPack(poolId);
    }

    function _close(uint256 poolId) internal {
        vm.prank(carol);
        vault.closeBlindPool(poolId);
        _finishClose(poolId);
    }

    function _finishClose(uint256 poolId) internal {
        while (!vault.closeComplete(poolId)) {
            vault.continueBlindPoolClose(poolId);
        }
    }

    function _reveal(uint256 poolId, bytes32 secret) internal {
        vm.roll(vm.getBlockNumber() + 6);
        vm.prank(carol);
        vault.revealBlindPool(poolId, secret);
    }

    // ============================================================ Critical #1

    function test_C1_MidEpochRip_NoInsolvency() public {
        uint256 a = _std(alice);
        uint256 b = _std(bob);
        vm.warp(block.timestamp + 1 hours);
        _fund(1 ether);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(bob);
        vault.ripSeal(b);
        vm.warp(block.timestamp + 1 days);
        streak.sync();
        uint256 owed = streak.pendingRewards(a) + streak.pendingRewards(b);
        assertLe(owed, 1 ether, "owed <= funded");
        assertEq(streak.pendingRewards(b), 0, "rip epoch forfeited by ripped pack");
        assertApproxEqAbs(streak.pendingRewards(a), 1 ether, 10, "remaining pack gets the epoch");
        vm.prank(alice);
        streak.claim(a);
        vm.prank(bob);
        vm.expectRevert(ShrinkStreakVault.NothingToClaim.selector);
        streak.claim(b);
    }

    function test_C1_SealAndRipSameBlock_CannotDrain() public {
        uint256 a = _std(alice);
        _fund(1 ether);
        skip(1 days + 1 hours);
        streak.sync();
        _fund(1 ether); // epoch 1
        for (uint256 i; i < 3; i++) {
            uint256 s = _std(bob);
            vm.prank(bob);
            vault.ripSeal(s);
            assertEq(streak.pendingRewards(s), 0);
        }
        skip(1 days);
        streak.sync();
        uint256 bobPaid;
        for (uint256 id = 1; id <= 4; id++) {
            if (nft.ownerOf(id) != bob) continue;
            vm.prank(bob);
            try streak.claim(id) returns (uint256 x) { bobPaid += x; } catch {}
        }
        assertEq(bobPaid, 0, "seal-and-rip packs earn nothing");
        vm.prank(alice);
        uint256 got = streak.claim(a);
        assertApproxEqAbs(got, 2 ether, 10, "alice receives both epochs");
    }

    function test_C1_RipExactlyAtEpochStart_Consistent() public {
        uint256 a = _std(alice);
        skip(1 days); // epoch boundary
        _fund(1 ether);
        vm.prank(alice);
        vault.ripSeal(a); // ripped at the first second of epoch 1
        skip(1 days);
        streak.sync();
        assertEq(streak.pendingRewards(a), 0);
        assertEq(streak.carry(), 1 ether, "unallocated epoch reward carries forward");
    }

    function testFuzz_C1_StreakVaultSolvency(uint256 seed) public {
        address[4] memory users = [alice, bob, carol, dave];
        uint256[] memory ids = new uint256[](12);
        uint256 count;
        uint256 totalPaid;

        for (uint256 step; step < 24; step++) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 action = seed % 8;

            if (action == 0 && count < 12) {
                // sealPack
                address u = users[(seed >> 8) % 4];
                ShrinkPackVault.SealTier tier = ShrinkPackVault.SealTier((seed >> 16) % 3);
                vm.prank(u);
                uint256 id = vault.sealPack(tier, ShrinkPackVault.PackMode.OpenContents, _one(address(tok), 10e18), 0);
                ids[count++] = id;
            } else if (action == 1) {
                // fundRewards
                uint256 amt = bound((seed >> 8) % 2 ether, 0.001 ether, 2 ether);
                _fund(amt);
            } else if (action == 2 && count > 0) {
                // onPackTransfer (sealed or ripped)
                uint256 id = ids[(seed >> 8) % count];
                address from = nft.ownerOf(id);
                address to = users[(seed >> 16) % 4];
                if (from != to) {
                    vm.prank(from);
                    nft.transferFrom(from, to, id);
                }
            } else if (action == 3 && count > 0) {
                // ripSeal
                uint256 id = ids[(seed >> 8) % count];
                if (!_ripped(id)) {
                    address owner = nft.ownerOf(id);
                    vm.prank(owner);
                    vault.ripSeal(id);
                }
            } else if (action == 4) {
                // sync
                streak.sync();
            } else if (action == 5 && count > 0) {
                // claim
                uint256 id = ids[(seed >> 8) % count];
                if (streak.pendingRewards(id) > 0) {
                    address owner = nft.ownerOf(id);
                    vm.prank(owner);
                    uint256 paid = streak.claim(id);
                    totalPaid += paid;
                }
            } else if (action == 6) {
                // withdrawCredit
                address u = users[(seed >> 8) % 4];
                if (streak.credit(u) > 0) {
                    vm.prank(u);
                    uint256 paid = streak.withdrawCredit();
                    totalPaid += paid;
                }
            } else {
                // advance time (exact epoch boundaries and sub-epoch steps)
                uint256 dt;
                uint256 mode = (seed >> 8) % 4;
                if (mode == 0) dt = 1 days;
                else if (mode == 1) dt = 6 hours;
                else if (mode == 2) dt = 2 days + 1 hours;
                else dt = (seed >> 16) % 3 days;
                skip(dt);
            }
        }

        // Finalize open epochs and verify every legitimate claim + credit withdrawal succeeds
        skip(2 days);
        streak.sync();

        uint256 remainingPending;
        for (uint256 i; i < count; i++) {
            uint256 pend = streak.pendingRewards(ids[i]);
            remainingPending += pend;
        }
        uint256 remainingCredit;
        for (uint256 i; i < 4; i++) {
            remainingCredit += streak.credit(users[i]);
        }
        assertLe(totalPaid + remainingPending + remainingCredit, streak.totalFunded(), "solvency: owed <= funded");

        for (uint256 i; i < count; i++) {
            if (streak.pendingRewards(ids[i]) > 0) {
                address owner = nft.ownerOf(ids[i]);
                vm.prank(owner);
                totalPaid += streak.claim(ids[i]);
            }
        }
        for (uint256 i; i < 4; i++) {
            if (streak.credit(users[i]) > 0) {
                vm.prank(users[i]);
                totalPaid += streak.withdrawCredit();
            }
        }
        assertEq(totalPaid, streak.totalClaimed(), "accounting matches");
        assertLe(totalPaid, streak.totalFunded(), "never overpaid");
        assertGe(address(streak).balance, streak.carry(), "carry remains backed by ETH");
    }

    // ============================================================ High #2

    function test_H2_CloseWithSurplusSlots_AndRecover() public {
        bytes32 secret = "h2";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 100e18);
        _slot(pid, 100e18);
        uint256 a = _buy(pid, alice);
        vm.warp(block.timestamp + 1 hours + 1);
        // anyone may close after the sales deadline
        vault.closeBlindPool(pid);
        _finishClose(pid);
        _reveal(pid, secret);
        vm.prank(alice);
        vault.ripSeal(a);
        assertEq(tok.balanceOf(address(vault)), 100e18, "one surplus slot left");

        // find surplus position
        uint256 surplusPos = 1;
        uint256[] memory pos = new uint256[](1);
        pos[0] = surplusPos;
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotPoolCreator.selector);
        vault.recoverSurplusSlots(pid, pos);
        uint256 before = tok.balanceOf(carol);
        vm.prank(carol);
        vault.recoverSurplusSlots(pid, pos);
        assertEq(tok.balanceOf(carol) - before, 100e18);
        assertEq(tok.balanceOf(address(vault)), 0);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.AlreadyRecovered.selector);
        vault.recoverSurplusSlots(pid, pos);
    }

    function test_H2_CannotRecoverSlotAssignedToPack() public {
        bytes32 secret = "h2b";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 10e18);
        _slot(pid, 20e18);
        _slot(pid, 30e18);
        uint256 a = _buy(pid, alice);
        uint256 b = _buy(pid, bob);
        _close(pid);
        _reveal(pid, secret);
        uint256[] memory pos = new uint256[](1);
        pos[0] = 0;
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.NotSurplusSlot.selector);
        vault.recoverSurplusSlots(pid, pos);
        pos[0] = 1;
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.NotSurplusSlot.selector);
        vault.recoverSurplusSlots(pid, pos);
        // recover the surplus first, then rip both packs: both still get their slots
        pos[0] = 2;
        vm.prank(carol);
        vault.recoverSurplusSlots(pid, pos);
        vm.prank(alice);
        vault.ripSeal(a);
        vm.prank(bob);
        vault.ripSeal(b);
        assertEq(tok.balanceOf(address(vault)), 0);
        assertTrue(vault.packSlotPlusOne(a) != vault.packSlotPlusOne(b));
    }

    function test_H2_NoSales_CreatorRecoversAllSlotsAfterDeadline() public {
        uint256 pid = _pool("h2c", 1 hours);
        _slot(pid, 10e18);
        uint256[] memory pos = new uint256[](1);
        pos[0] = 0;
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.SalesNotEnded.selector);
        vault.recoverSurplusSlots(pid, pos);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(carol);
        vault.recoverSurplusSlots(pid, pos);
        assertEq(tok.balanceOf(address(vault)), 0);
    }

    // ============================================================ High #3

    function test_H3_FallbackDelayEnforced_AndTwoStep() public {
        bytes32 secret = "h3";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _slot(pid, 2e18);
        _buy(pid, alice);
        _buy(pid, bob);
        _close(pid);
        vm.warp(block.timestamp + 1 hours + 1 days + 1);
        vm.roll(block.number + 10);
        // step 1: arm only, not revealed
        vault.finalizeBlindPoolFallback(pid);
        (,,,,,,,,,, bool revealed) = vault.pools(pid);
        assertFalse(revealed, "arming does not reveal");
        vm.roll(block.number + 255);
        vm.expectRevert(ShrinkPackVault.RevealNotExpired.selector);
        vault.finalizeBlindPoolFallback(pid);
        vm.roll(block.number + 1);
        vault.finalizeBlindPoolFallback(pid);
        (,,,,,,,,,, revealed) = vault.pools(pid);
        assertTrue(revealed);
    }

    function test_H3_FallbackNotOpenRightAfterDeadline() public {
        bytes32 secret = "h3b";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _buy(pid, alice);
        _close(pid);
        // sales deadline passed but curator still has REVEAL_GRACE
        skip(1 hours + 1);
        vm.roll(vm.getBlockNumber() + 6);
        vm.expectRevert(ShrinkPackVault.RevealNotExpired.selector);
        vault.finalizeBlindPoolFallback(pid);
        // honest curator can still reveal after the sales deadline
        vm.prank(carol);
        vault.revealBlindPool(pid, secret);
    }

    function test_H3_FallbackSeedFixedBeforeFinalize_NoReroll() public {
        bytes32 secret = "h3c";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _buy(pid, alice);
        _close(pid);
        skip(2 days);
        vault.finalizeBlindPoolFallback(pid);
        (,,, uint64 arm, uint64 entBlock,,,,,,) = vault.poolExt(pid);
        assertEq(entBlock, arm + vault.FALLBACK_DELAY() - 1, "entropy block fixed in the future at arm time");
        vm.roll(vm.getBlockNumber() + 300);
        vault.finalizeBlindPoolFallback(pid);
        (,, bytes32 seed,,,,,,,,) = vault.pools(pid);
        bytes32 ent = blockhash(entBlock);
        assertEq(seed, keccak256(abi.encode(ent, pid, keccak256(abi.encode(secret, carol)), bytes32(0))));
        assertTrue(seed != keccak256(abi.encode(blockhash(block.number - 1), pid, keccak256(abi.encode(secret, carol)))));
    }

    // ============================================================ Medium #4

    function test_M4_CannotBuyUnbackedPack() public {
        uint256 pid = _pool("m4", 1 hours);
        uint256 before = shrink.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.SalesNotOpen.selector);
        vault.buyBlindPack(pid);
        assertEq(shrink.balanceOf(alice), before, "no burn");
        _slot(pid, 1e18);
        _buy(pid, alice);
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.PoolFull.selector);
        vault.buyBlindPack(pid);
    }

    function test_M4_AnyoneCanCloseAfterSalesDeadline() public {
        bytes32 secret = "m4b";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _slot(pid, 1e18);
        uint256 a = _buy(pid, alice);
        vm.prank(dave);
        vm.expectRevert(ShrinkPackVault.NotPoolCreator.selector);
        vault.closeBlindPool(pid);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(dave);
        vault.closeBlindPool(pid);
        _finishClose(pid);
        vm.warp(block.timestamp + 1 days + 1);
        vault.finalizeBlindPoolFallback(pid);
        vm.roll(block.number + 256);
        vault.finalizeBlindPoolFallback(pid);
        vm.prank(alice);
        vault.ripSeal(a);
        assertTrue(_ripped(a));
    }

    // ============================================================ Medium #5

    function test_M5_SlotBoundToPackIndex_IndependentOfRipOrder() public {
        bytes32 secret = "m5";
        uint256[4] memory slotsA;
        uint256[4] memory slotsB;
        address[4] memory buyers = [alice, bob, dave, carol];
        uint256 pid = _pool(secret, 1 hours);
        uint256[4] memory ids;
        for (uint256 i; i < 4; i++) _slot(pid, (i + 1) * 1e18);
        for (uint256 i; i < 4; i++) ids[i] = _buy(pid, buyers[i]);
        _close(pid);
        _reveal(pid, secret);

        uint256 snap = vm.snapshotState();
        for (uint256 i; i < 4; i++) {
            vm.prank(buyers[i]);
            vault.ripSeal(ids[i]);
            slotsA[i] = vault.packSlotPlusOne(ids[i]);
        }

        vm.revertToState(snap);
        for (uint256 i = 4; i > 0; i--) {
            vm.prank(buyers[i - 1]);
            vault.ripSeal(ids[i - 1]);
        }
        for (uint256 i; i < 4; i++) {
            slotsB[i] = vault.packSlotPlusOne(ids[i]);
            assertEq(slotsA[i], slotsB[i], "pack index decides slot, not rip order");
        }
        // permutation: all distinct
        for (uint256 i; i < 4; i++) for (uint256 j = i + 1; j < 4; j++) assertTrue(slotsA[i] != slotsA[j]);
    }

    // ============================================================ Medium #6

    function test_M6_RevealSeedUsesPrecommittedFutureBlock() public {
        bytes32 secret = "m6";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _buy(pid, alice);
        uint256 closeBlock = block.number;
        _close(pid);
        (, uint64 entBlock,,,,,,,,,) = vault.poolExt(pid);
        assertEq(entBlock, closeBlock + 5);
        // cannot reveal in close block or before entropy block
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.EntropyNotReady.selector);
        vault.revealBlindPool(pid, secret);
        vm.roll(entBlock);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.EntropyNotReady.selector);
        vault.revealBlindPool(pid, secret);
        vm.roll(uint256(entBlock) + 1);
        vm.prevrandao(bytes32(uint256(123)));
        vm.prank(carol);
        vault.revealBlindPool(pid, secret);
        (,, bytes32 seed1,,,,,,,,) = vault.pools(pid);
        assertEq(seed1, keccak256(abi.encode(secret, pid, blockhash(entBlock))));
    }

    function test_M6_RevealBlockChoiceDoesNotChangeSeed() public {
        bytes32 secret = "m6b";
        uint256 snap = vm.snapshotState();
        bytes32[2] memory seeds;
        for (uint256 k; k < 2; k++) {
            vm.revertToState(snap);
            uint256 pid = _pool(secret, 1 hours);
            _slot(pid, 1e18);
            _buy(pid, alice);
            _close(pid);
            vm.roll(block.number + 6 + k * 37);
            vm.prevrandao(bytes32(uint256(k + 1)));
            vm.prank(carol);
            vault.revealBlindPool(pid, secret);
            (,, seeds[k],,,,,,,,) = vault.pools(pid);
        }
        assertEq(seeds[0], seeds[1], "seed independent of reveal block");
    }

    function test_M6_LateRevealUsesPinnedOrHistoryHash() public {
        bytes32 secret = "m6c";
        uint256 pid = _pool(secret, 30 days);
        _slot(pid, 1e18);
        _buy(pid, alice);
        _close(pid);
        (, uint64 entBlock,,,,,,,,,) = vault.poolExt(pid);
        vm.roll(uint256(entBlock) + 10);
        vault.pinEntropy(pid);
        (,,,,,, bool pinned, bytes32 pinnedHash,,,) = vault.poolExt(pid);
        assertTrue(pinned);
        assertEq(pinnedHash, blockhash(entBlock));
        // far beyond any block-hash history
        vm.roll(vm.getBlockNumber() + 100_000);
        vm.prank(carol);
        vault.revealBlindPool(pid, secret);
        (,, bytes32 seed,,,,,,,,) = vault.pools(pid);
        assertEq(seed, keccak256(abi.encode(secret, pid, pinnedHash)));
    }

    function test_M6_ExpiredUnpinnedEntropyCannotBeRerolled() public {
        bytes32 secret = "m6d";
        uint256 pid = _pool(secret, 1 hours);
        _slot(pid, 1e18);
        _buy(pid, alice);
        _close(pid);
        (, uint64 entBlock,,,,,,,,,) = vault.poolExt(pid);
        // advance past 256-block window without pinning entropy
        vm.roll(vm.getBlockNumber() + 300);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.EntropyExpired.selector);
        vault.revealBlindPool(pid, secret);
        (,,,,,,,,,, bool revealed) = vault.pools(pid);
        assertFalse(revealed, "expired unpinned entropy must not reveal");
        (, uint64 stillEnt,,,,,,,,,) = vault.poolExt(pid);
        assertEq(stillEnt, entBlock, "entropy block is not re-rolled");
    }

    // ============================================================ Medium #7

    function test_M7_PoisonedItemDoesNotLockPack() public {
        SwitchERC20 bad = new SwitchERC20();
        bad.mint(alice, 10e18);
        vm.prank(alice);
        bad.approve(address(vault), type(uint256).max);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](2);
        items[0] = _erc20(address(bad), 5e18);
        items[1] = _erc20(address(tok), 100e18);
        uint256 id = _seal(alice, items);
        bad.setBlocked(true);

        vm.prank(alice);
        vm.expectRevert();
        vault.ripSeal(id);
        assertFalse(_ripped(id), "happy path stays atomic");

        vm.prank(alice);
        vault.ripSealPartial(id);
        assertTrue(_ripped(id));
        assertEq(tok.balanceOf(alice), 1_000_000e18, "honest item delivered");
        assertEq(vault.pendingItemCount(id), 1);
        assertEq(vault.ripper(id), alice);

        // selling the souvenir does not hand over the stuck item
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        uint256[] memory idx = new uint256[](1);
        idx[0] = 0;
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.NotRipper.selector);
        vault.releaseItems(id, idx);

        vm.prank(alice);
        vault.releaseItems(id, idx); // still blocked: stays pending
        assertEq(vault.pendingItemCount(id), 1);
        bad.setBlocked(false);
        vm.prank(alice);
        vault.releaseItems(id, idx);
        assertEq(vault.pendingItemCount(id), 0);
        assertEq(bad.balanceOf(alice), 10e18);
    }

    function test_M7_GasBurningTokenContained() public {
        SwitchERC20 bad = new SwitchERC20();
        bad.mint(alice, 10e18);
        vm.prank(alice);
        bad.approve(address(vault), type(uint256).max);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](2);
        items[0] = _erc20(address(bad), 5e18);
        items[1] = _erc20(address(tok), 7e18);
        uint256 id = _seal(alice, items);
        bad.setBurnGas(true);
        vm.prank(alice);
        vault.ripSealPartial{gas: 5_000_000}(id);
        assertEq(tok.balanceOf(address(vault)), 0);
        assertEq(vault.pendingItemCount(id), 1);
    }

    function test_M7_OnlyOwnerCanPartialRip() public {
        uint256 id = _std(alice);
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.NotOwner.selector);
        vault.ripSealPartial(id);
    }

    // ============================================================ Medium #8

    function test_M8_SouvenirSaleSettlesRewardsToSeller() public {
        uint256 a = _std(alice);
        _std(bob);
        _fund(1 ether);
        vm.warp(block.timestamp + 1 days + 1 hours);
        streak.sync();
        vm.prank(alice);
        vault.ripSeal(a);
        uint256 earned = streak.pendingRewards(a);
        assertGt(earned, 0);
        vm.prank(alice);
        nft.transferFrom(alice, bob, a);
        assertEq(streak.credit(alice), earned, "seller keeps earned rewards");
        assertEq(streak.pendingRewards(a), 0, "buyer gets nothing of seller's rewards");
        vm.prank(bob);
        vm.expectRevert(ShrinkStreakVault.NothingToClaim.selector);
        streak.claim(a);
    }

    // ============================================================ Low #12

    function test_L12_ERC721PassedAsERC20Rejected() public {
        ERC721AsERC20 n = new ERC721AsERC20();
        n.mint(alice, 7);
        vm.prank(alice);
        n.setApprovalForAll(address(vault), true);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.BadItem.selector);
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _one(address(n), 7), 0);
        assertEq(n.ownerOf(7), alice);
    }

    // ============================================================ Low #13

    function test_L13_PhantomERC721And1155Rejected() public {
        PhantomToken ph = new PhantomToken();
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(ph), 1e18, 1);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.BadItem.selector);
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC1155, address(ph), 5, 1000);
        vm.prank(alice);
        vm.expectRevert();
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
    }

    function test_L13_RealERC721And1155StillWork() public {
        n721.mint(alice, 1);
        n1155.mint(alice, 5, 10);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](2);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(n721), 1, 1);
        items[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC1155, address(n1155), 5, 10);
        uint256 id = _seal(alice, items);
        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(n721.ownerOf(1), alice);
        assertEq(n1155.balanceOf(alice, 5), 10);
    }

    // ============================================================ Low #15

    function test_L15_CloseBlindPoolNonReentrant() public {
        CloseOnCallback cb = new CloseOnCallback(vault);
        CallbackERC20 hookTok = new CallbackERC20();
        vm.prank(address(cb));
        uint256 pid = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256("x"), 1 days);
        cb.setPool(pid);
        tok.mint(address(cb), 10e18);
        hookTok.mint(address(cb), 10e18);
        vm.startPrank(address(cb));
        tok.approve(address(vault), type(uint256).max);
        hookTok.approve(address(vault), type(uint256).max);
        vault.addBlindSlot(pid, _one(address(tok), 1e18));
        vault.addBlindSlot(pid, _one(address(hookTok), 1e18));
        vault.openSales(pid);
        vm.stopPrank();
        vm.prank(alice);
        vault.buyBlindPack(pid);
        assertTrue(cb.tried(), "sender callback fired during addBlindSlot");
        assertFalse(cb.closedOk(), "close from callback blocked by nonReentrant");
        (,,,,,,,,, bool closed,) = vault.pools(pid);
        assertFalse(closed);
    }

    // ============================================================ Low #16

    function test_L16_PackCannotBeSentToProtocolContracts() public {
        uint256 id = _std(alice);
        address[3] memory bad = [address(vault), address(nft), address(streak)];
        for (uint256 i; i < 3; i++) {
            vm.prank(alice);
            vm.expectRevert(ShrinkSealNFT.ProtocolRecipient.selector);
            nft.transferFrom(alice, bad[i], id);
        }
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        assertEq(nft.ownerOf(id), bob);
    }

    // ============================================================ Low #17

    function test_L17_NoRewardsStrandedAfter400UnclosedEpochs() public {
        _fund(1 ether); // no packs yet: carried
        vm.warp(block.timestamp + 450 days);
        vm.expectRevert(ShrinkStreakVault.NotSynced.selector);
        _std(alice);
        for (uint256 i; i < 3; i++) streak.sync();
        uint256 a = _std(alice);
        vm.warp(block.timestamp + 2 days);
        streak.sync();
        assertApproxEqAbs(streak.pendingRewards(a), 1 ether, 10, "carried ETH reaches the first pack");
    }

    // ============================================================ Low #19

    function test_L19_RipClearsApprovalAndMarksSouvenir() public {
        uint256 id = _std(alice);
        vm.prank(alice);
        nft.approve(bob, id);
        assertEq(nft.getApproved(id), bob);
        assertFalse(nft.isTornWrapper(id));
        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(nft.getApproved(id), address(0), "approval cleared on rip");
        assertTrue(nft.isTornWrapper(id));
        assertEq(nft.rippedStatus(id), "TORN_WRAPPER_SOUVENIR");
        vm.prank(bob);
        vm.expectRevert(ShrinkSealNFT.NotAuthorized.selector);
        nft.transferFrom(alice, bob, id);
    }

    // ============================================================ QUOTRONS allowlist

    function _deployQuotrons() internal {
        address[] memory list = new address[](3);
        list[0] = HQ;
        list[1] = TEMPLARS;
        list[2] = PRTSCN;
        _deploy(true, list);
        vm.etch(HQ, address(new MockHardwiredQUOTRON()).code);
        vm.etch(TEMPLARS, address(n721).code);
        vm.etch(PRTSCN, address(n721).code);
    }

    function _nftItem(address c, uint256 id) internal pure returns (ShrinkPackVault.Item memory) {
        return ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, c, id, 1);
    }

    function _sealNfts(address who, address c1, uint256 id1, address c2, uint256 id2) internal returns (uint256) {
        MockERC721(c1).mint(who, id1);
        vm.prank(who);
        MockERC721(c1).setApprovalForAll(address(vault), true);
        uint256 n = c2 == address(0) ? 1 : 2;
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](n);
        items[0] = _nftItem(c1, id1);
        if (n == 2) {
            MockERC721(c2).mint(who, id2);
            vm.prank(who);
            MockERC721(c2).setApprovalForAll(address(vault), true);
            items[1] = _nftItem(c2, id2);
        }
        return _seal(who, items);
    }

    function test_Q_AllowlistInitialized() public {
        _deployQuotrons();
        assertTrue(streak.eligibleCollection(HQ));
        assertTrue(streak.eligibleCollection(TEMPLARS));
        assertTrue(streak.eligibleCollection(PRTSCN));
        assertTrue(streak.requireEligibleAsset());
        assertEq(streak.allowlistCurator(), curatorAdmin);
    }

    function test_Q_SpamPackEarnsNothing_SealingStillPermissionless() public {
        _deployQuotrons();
        uint256 spam = _std(bob); // plain ERC-20 pack: allowed, but not eligible
        uint256 good = _sealNfts(alice, TEMPLARS, 1, address(0), 0);
        assertEq(streak.effectiveBase(spam), 0);
        assertEq(streak.effectiveBase(good), 1e18);
        _fund(1 ether);
        vm.warp(block.timestamp + 1 days + 1);
        streak.sync();
        assertEq(streak.pendingRewards(spam), 0, "spam earns nothing");
        assertApproxEqAbs(streak.pendingRewards(good), 1 ether, 10);
    }

    function test_Q_BoostQuotronPlusPartner() public {
        _deployQuotrons();
        uint256 boosted = _sealNfts(alice, HQ, 1, TEMPLARS, 2);
        uint256 plain = _sealNfts(bob, HQ, 3, address(0), 0);
        assertEq(vault.streakProfileBps(boosted), 12_500);
        assertEq(streak.effectiveBase(boosted), 1.25e18);
        assertEq(streak.effectiveBase(plain), 1e18);
        _fund(2.25 ether);
        vm.warp(block.timestamp + 1 days + 1);
        streak.sync();
        // equal age: split 1.25 : 1
        assertApproxEqAbs(streak.pendingRewards(boosted), 1.25 ether, 10);
        assertApproxEqAbs(streak.pendingRewards(plain), 1 ether, 10);
        assertLe(streak.pendingRewards(boosted) + streak.pendingRewards(plain), 2.25 ether);
    }

    function test_Q_AllowlistCuratorOnlyAndNoCustody() public {
        _deployQuotrons();
        vm.prank(alice);
        vm.expectRevert(ShrinkStreakVault.NotAllowlistCurator.selector);
        streak.setEligibleCollection(address(tok), true);
        vm.prank(curatorAdmin);
        streak.setEligibleCollection(address(tok), true);
        assertTrue(streak.eligibleCollection(address(tok)));
        // curator has no way to pull ETH
        _fund(1 ether);
        vm.prank(curatorAdmin);
        (bool ok,) = address(streak).call(abi.encodeWithSignature("withdraw(uint256)", 1 ether));
        assertFalse(ok);
        assertEq(address(streak).balance, 1 ether);
    }

    function test_Q_BlindPoolProfileAtClose() public {
        _deployQuotrons();
        bytes32 secret = "qb";
        uint256 pid = _pool(secret, 1 hours);
        // slot with spam token only
        _slot(pid, 1e18);
        MockERC721(TEMPLARS).mint(carol, 9);
        vm.prank(carol);
        MockERC721(TEMPLARS).setApprovalForAll(address(vault), true);
        ShrinkPackVault.Item[] memory it = new ShrinkPackVault.Item[](1);
        it[0] = _nftItem(TEMPLARS, 9);
        vm.prank(carol);
        vault.addBlindSlot(pid, it);
        uint256 a = _buy(pid, alice);
        uint256 b = _buy(pid, bob);
        assertEq(streak.effectiveBase(a), 0, "unknown contents: no weight before close");
        _close(pid);
        assertEq(streak.effectiveBase(a), 0, "pool has a spam slot: not eligible");
        assertEq(streak.effectiveBase(b), 0);
    }

    // ============================================================ fee router

    function test_Router_Splits75_25() public {
        MockPot pot = new MockPot();
        ShrinkFeeRouter router = new ShrinkFeeRouter(payable(address(streak)), payable(address(pot)), 7500);
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(router).call{value: 4 ether}("");
        assertTrue(ok);
        (uint256 s, uint256 q) = router.distribute();
        assertEq(s, 3 ether);
        assertEq(q, 1 ether);
        assertEq(address(pot).balance, 1 ether);
        assertEq(streak.totalFunded(), 3 ether);
        assertEq(address(router).balance, 0);
    }

    function test_Router_NoAdminPaths() public {
        MockPot pot = new MockPot();
        ShrinkFeeRouter router = new ShrinkFeeRouter(payable(address(streak)), payable(address(pot)), 7500);
        bytes4[4] memory sels = [
            bytes4(keccak256("owner()")),
            bytes4(keccak256("withdraw(uint256)")),
            bytes4(keccak256("sweep(address)")),
            bytes4(keccak256("setStreakBps(uint16)"))
        ];
        for (uint256 i; i < 4; i++) {
            (bool ok,) = address(router).call(abi.encodePacked(sels[i], bytes32(uint256(1))));
            assertFalse(ok);
        }
    }

    function test_Q_BoostFlatAndRemovalDoesNotSlashSealedPacks() public {
        _deployQuotrons();
        // Pack 2 Hardwired QUOTRONS + 1 Templar + 1 PRTSCN (4 items) -> still flat 1.25x, never stacks
        MockHardwiredQUOTRON(HQ).mint(alice, 101);
        MockHardwiredQUOTRON(HQ).mint(alice, 102);
        MockERC721(TEMPLARS).mint(alice, 201);
        MockERC721(PRTSCN).mint(alice, 301);
        vm.startPrank(alice);
        MockHardwiredQUOTRON(HQ).setApprovalForAll(address(vault), true);
        MockERC721(TEMPLARS).setApprovalForAll(address(vault), true);
        MockERC721(PRTSCN).setApprovalForAll(address(vault), true);
        ShrinkPackVault.Item[] memory stacked = new ShrinkPackVault.Item[](4);
        stacked[0] = _nftItem(HQ, 101);
        stacked[1] = _nftItem(HQ, 102);
        stacked[2] = _nftItem(TEMPLARS, 201);
        stacked[3] = _nftItem(PRTSCN, 301);
        uint256 multiId = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, stacked, 0);
        vm.stopPrank();

        assertEq(vault.streakProfileBps(multiId), 12_500, "combo boost is strictly flat 1.25x");
        assertEq(streak.effectiveBase(multiId), 1.25e18);

        // Removing collections from allowlist never slashes already-sealed packs
        vm.startPrank(curatorAdmin);
        streak.setEligibleCollection(HQ, false);
        streak.setEligibleCollection(TEMPLARS, false);
        streak.setEligibleCollection(PRTSCN, false);
        vm.stopPrank();

        assertEq(streak.effectiveBase(multiId), 1.25e18, "existing sealed pack keeps snapshotted boost");
        _fund(1 ether);
        skip(1 days + 1);
        streak.sync();
        assertApproxEqAbs(streak.pendingRewards(multiId), 1 ether, 10, "existing pack still earns full epoch");

        // Newly sealed pack after removal earns 0
        uint256 afterId = _sealNfts(bob, HQ, 103, TEMPLARS, 202);
        assertEq(streak.effectiveBase(afterId), 0, "new pack after removal is ineligible");
    }

    function test_Router_IsolatesQuotronsFailureAndFlushes() public {
        TogglePot pot = new TogglePot();
        ShrinkFeeRouter router = new ShrinkFeeRouter(payable(address(streak)), payable(address(pot)), 7500);
        pot.setReject(true);

        vm.deal(address(this), 10 ether);
        (bool ok,) = address(router).call{value: 4 ether}("");
        assertTrue(ok);

        // distribute() still funds ShrinkStreakVault even when QUOTRONS converter rejects ETH
        (uint256 s1, uint256 q1) = router.distribute();
        assertEq(s1, 3 ether);
        assertEq(q1, 1 ether);
        assertEq(streak.totalFunded(), 3 ether, "streak vault funded despite converter failure");
        assertEq(router.quotronsPending(), 1 ether, "failed QUOTRONS leg parked in quotronsPending");
        assertEq(router.totalToQuotrons(), 0);
        assertEq(address(pot).balance, 0);

        // Calling distribute() with no new ETH reverts (quotronsPending is excluded from available balance)
        vm.expectRevert(ShrinkFeeRouter.NothingToDistribute.selector);
        router.distribute();

        // Second deposit splits only the new 4 ETH, accumulating quotronsPending to 2 ETH
        (ok,) = address(router).call{value: 4 ether}("");
        assertTrue(ok);
        router.distribute();
        assertEq(streak.totalFunded(), 6 ether);
        assertEq(router.quotronsPending(), 2 ether);

        // flushQuotrons reverts while converter still rejects
        vm.expectRevert(ShrinkFeeRouter.EthTransferFailed.selector);
        router.flushQuotrons();

        // Once converter accepts again, anyone can flushQuotrons()
        pot.setReject(false);
        vm.prank(alice);
        uint256 flushed = router.flushQuotrons();
        assertEq(flushed, 2 ether);
        assertEq(router.quotronsPending(), 0);
        assertEq(router.totalToQuotrons(), 2 ether);
        assertEq(address(pot).balance, 2 ether);
        assertEq(address(router).balance, 0);
    }

    // ============================================================ Direct-push ERC-721 staging (ERC721-C)

    MockERC721C c721;

    event ERC721Staged(address indexed depositor, address indexed token, uint256 indexed tokenId);
    event ERC721Unstaged(address indexed depositor, address indexed token, uint256 indexed tokenId);

    function _setupC() internal {
        c721 = new MockERC721C();
    }

    function _push(address who, MockERC721C t, uint256 id) internal {
        vm.prank(who);
        t.safeTransferFrom(who, address(vault), id);
    }

    function _items721(address t, uint256 id) internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, t, id, 1);
    }

    function test_Push_StageSealRip_SingleItem() public {
        _setupC();
        c721.mint(alice, 7);
        vm.expectEmit(true, true, true, true, address(vault));
        emit ERC721Staged(alice, address(c721), 7);
        _push(alice, c721, 7);
        assertEq(c721.ownerOf(7), address(vault));
        assertEq(vault.stagedERC721Owner(address(c721), 7), alice);

        uint256 id = _seal(alice, _items721(address(c721), 7));
        assertEq(vault.stagedERC721Owner(address(c721), 7), address(0), "staging consumed");
        assertEq(nft.ownerOf(id), alice);
        assertEq(c721.ownerOf(7), address(vault));

        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(c721.ownerOf(7), alice, "rip returns pushed NFT");
    }

    function test_Push_MixedStagedAndPulledItems() public {
        _setupC();
        c721.mint(alice, 1);
        _push(alice, c721, 1);
        n721.mint(alice, 50); // plain ERC-721, pulled normally
        n1155.mint(alice, 3, 5);

        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](4);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(n721), 50, 1);
        items[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(c721), 1, 1);
        items[2] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC1155, address(n1155), 3, 5);
        items[3] = _erc20(address(tok), 100e18);
        uint256 id = _seal(alice, items);

        assertEq(vault.stagedERC721Owner(address(c721), 1), address(0));
        assertEq(n721.ownerOf(50), address(vault));
        assertEq(c721.ownerOf(1), address(vault));
        assertEq(n1155.balanceOf(address(vault), 3), 5);

        vm.prank(alice);
        vault.ripSealPartial(id);
        assertEq(vault.pendingItemCount(id), 0);
        assertEq(n721.ownerOf(50), alice);
        assertEq(c721.ownerOf(1), alice);
        assertEq(n1155.balanceOf(alice, 3), 5);
        assertEq(tok.balanceOf(alice), 1_000_000e18);
    }

    function test_Push_NormalPullStillWorksAndIsNotStaged() public {
        n721.mint(alice, 9);
        uint256 id = _seal(alice, _items721(address(n721), 9));
        assertEq(vault.stagedERC721Owner(address(n721), 9), address(0), "vault pull never stages");
        assertEq(n721.ownerOf(9), address(vault));
        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(n721.ownerOf(9), alice);
    }

    function test_Push_WithdrawEscapeHatch() public {
        _setupC();
        c721.mint(alice, 4);
        _push(alice, c721, 4);

        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.NotStagedOwner.selector);
        vault.withdrawStagedERC721(address(c721), 4);

        vm.expectEmit(true, true, true, true, address(vault));
        emit ERC721Unstaged(alice, address(c721), 4);
        vm.prank(alice);
        vault.withdrawStagedERC721(address(c721), 4);
        assertEq(c721.ownerOf(4), alice);
        assertEq(vault.stagedERC721Owner(address(c721), 4), address(0));

        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotStagedOwner.selector);
        vault.withdrawStagedERC721(address(c721), 4);

        // cannot withdraw after it has been sealed
        _push(alice, c721, 4);
        _seal(alice, _items721(address(c721), 4));
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotStagedOwner.selector);
        vault.withdrawStagedERC721(address(c721), 4);
        assertEq(c721.ownerOf(4), address(vault));
    }

    function test_Push_AddBlindSlotWithStagedItem() public {
        _setupC();
        uint256 poolId = _pool(bytes32("s"), 2 days);
        c721.mint(carol, 11);
        _push(carol, c721, 11);
        vm.prank(carol);
        uint256 slot = vault.addBlindSlot(poolId, _items721(address(c721), 11));
        assertEq(slot, 0);
        assertEq(vault.stagedERC721Owner(address(c721), 11), address(0));
        ShrinkPackVault.Item[] memory s = vault.poolSlot(poolId, 0);
        assertEq(s[0].token, address(c721));
        assertEq(s[0].id, 11);

        uint256 pack = _buy(poolId, alice);
        _close(poolId);
        _reveal(poolId, bytes32("s"));
        vm.prank(alice);
        vault.ripSeal(pack);
        assertEq(c721.ownerOf(11), alice, "blind buyer receives pushed QUOTRON-style NFT");
    }

    function test_Push_BlindSlotCreatorMismatchCannotUseOthersStaged() public {
        _setupC();
        uint256 poolId = _pool(bytes32("s"), 2 days);
        c721.mint(alice, 12);
        _push(alice, c721, 12);
        // carol (creator) tries to stock a slot with alice's staged NFT: falls to pull path and fails
        vm.prank(carol);
        vm.expectRevert();
        vault.addBlindSlot(poolId, _items721(address(c721), 12));
        assertEq(vault.stagedERC721Owner(address(c721), 12), alice);
    }

    function test_Push_ThirdPartyOperatorRejected() public {
        // Plain ERC-721 that lets an approved operator move tokens: the vault itself must reject operator pushes.
        n721.mint(alice, 2);
        vm.prank(alice);
        n721.setApprovalForAll(bob, true);
        vm.prank(bob);
        vm.expectRevert(bytes("receiver")); // MockERC721 bubbles the vault's DirectPushOnly revert
        n721.safeTransferFrom(alice, address(vault), 2);
        // Direct call as the token: operator != from -> DirectPushOnly
        vm.prank(address(n721));
        vm.expectRevert(ShrinkPackVault.DirectPushOnly.selector);
        vault.onERC721Received(bob, alice, 2, "");
        assertEq(n721.ownerOf(2), alice);
        assertEq(vault.stagedERC721Owner(address(n721), 2), address(0));

        // ERC721-C level-3 mock: an approved third-party operator is refused by the token's validator.
        _setupC();
        c721.mint(alice, 2);
        vm.prank(alice);
        c721.setApprovalForAll(bob, true);
        vm.prank(bob);
        vm.expectRevert(bytes("operator blocked"));
        c721.safeTransferFrom(alice, address(vault), 2);
        assertEq(c721.ownerOf(2), alice);
    }

    function test_Push_MintToVaultRejected() public {
        _setupC();
        vm.expectRevert(bytes("receiver")); // safeMint bubbles the receiver revert (DirectPushOnly)
        c721.safeMint(address(vault), 77);
        assertEq(c721.ownerOf(77), address(0));
        assertEq(vault.stagedERC721Owner(address(c721), 77), address(0));

        // Direct call from a token contract claiming from == 0 is rejected with DirectPushOnly.
        vm.prank(address(c721));
        vm.expectRevert(ShrinkPackVault.DirectPushOnly.selector);
        vault.onERC721Received(address(c721), address(0), 77, "");
    }

    function test_Push_SealNFTCannotBeStaged() public {
        uint256 id = _std(alice);
        vm.prank(alice);
        vm.expectRevert(); // ShrinkSealNFT refuses protocol recipients (ProtocolRecipient)
        nft.safeTransferFrom(alice, address(vault), id);
        assertEq(nft.ownerOf(id), alice);
    }

    function test_Push_DuplicateStagedItemInSameSealRejected() public {
        _setupC();
        c721.mint(alice, 5);
        _push(alice, c721, 5);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](2);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(c721), 5, 1);
        items[1] = items[0];
        vm.prank(alice);
        vm.expectRevert();
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
        assertEq(vault.stagedERC721Owner(address(c721), 5), alice, "revert keeps staging");
    }

    function test_Push_OtherUserCannotConsumeStagedNFT() public {
        _setupC();
        c721.mint(alice, 6);
        _push(alice, c721, 6);
        vm.prank(alice);
        c721.setApprovalForAll(address(vault), true);
        vm.prank(bob);
        vm.expectRevert();
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _items721(address(c721), 6), 0);
        assertEq(vault.stagedERC721Owner(address(c721), 6), alice);
        assertEq(c721.ownerOf(6), address(vault));
        // rightful depositor can still seal
        uint256 id = _seal(alice, _items721(address(c721), 6));
        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(c721.ownerOf(6), alice);
    }

    function test_Push_WithdrawReentrancyBlocked() public {
        _setupC();
        StagedReenterer attacker = new StagedReenterer(ShrinkPackVaultLike(address(vault)), c721);
        c721.mint(address(attacker), 8);
        attacker.push(8);
        assertEq(vault.stagedERC721Owner(address(c721), 8), address(attacker));
        attacker.withdraw(8);
        assertTrue(attacker.reentryBlocked(), "reentrant withdraw reverted");
        assertEq(c721.ownerOf(8), address(attacker));
        assertEq(vault.stagedERC721Owner(address(c721), 8), address(0));
    }

    function test_Push_PullCannotBeHijackedByStagedRecordOfCallback() public {
        // A vault pull (approve + sealPack) of an ERC721-C token reverts at the validator, staging nothing.
        _setupC();
        c721.mint(alice, 21);
        vm.prank(alice);
        c721.setApprovalForAll(address(vault), true);
        vm.prank(alice);
        vm.expectRevert(bytes("operator blocked"));
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _items721(address(c721), 21), 0);
        assertEq(vault.stagedERC721Owner(address(c721), 21), address(0));
        assertEq(c721.ownerOf(21), alice);
    }
}

contract MockPot {
    receive() external payable {}
}

contract TogglePot {
    bool public reject;
    function setReject(bool r) external { reject = r; }
    receive() external payable {
        require(!reject, "paused");
    }
}

/// @dev ERC721-C style mock: Transfer Validator security level 3 (operator allowlist). Any transfer where
///      msg.sender != from is refused, exactly like Hardwired QUOTRONS refusing an un-allowlisted operator.
contract MockERC721C {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function safeMint(address to, uint256 id) external {
        ownerOf[id] = to;
        _check(to, msg.sender, address(0), id);
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function transferFrom(address from, address to, uint256 id) public {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from, "operator blocked");
        ownerOf[id] = to;
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        transferFrom(from, to, id);
        _check(to, msg.sender, from, id);
    }

    function _check(address to, address operator, address from, uint256 id) internal {
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, operator, from, id, bytes("")));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0x150b7a02, "receiver");
        }
    }
}

interface IStagedVault {
    function withdrawStagedERC721(address token, uint256 tokenId) external;
}

/// @dev Contract holder that re-enters withdrawStagedERC721 from its onERC721Received callback.
contract StagedReenterer {
    ShrinkPackVaultLike public vault;
    MockERC721C public token;
    bool public armed;
    bool public reentryBlocked;

    constructor(ShrinkPackVaultLike v, MockERC721C t) {
        vault = v;
        token = t;
    }

    function push(uint256 id) external {
        token.safeTransferFrom(address(this), address(vault), id);
    }

    function withdraw(uint256 id) external {
        armed = true;
        vault.withdrawStagedERC721(address(token), id);
        armed = false;
    }

    function onERC721Received(address, address, uint256 id, bytes calldata) external returns (bytes4) {
        if (armed) {
            armed = false;
            try vault.withdrawStagedERC721(address(token), id) {
                reentryBlocked = false;
            } catch {
                reentryBlocked = true;
            }
        }
        return 0x150b7a02;
    }
}

interface ShrinkPackVaultLike {
    function withdrawStagedERC721(address token, uint256 tokenId) external;
}
