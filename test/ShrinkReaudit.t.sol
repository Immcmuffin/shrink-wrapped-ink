// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {MockERC20, MockERC721} from "./mocks/Mocks.sol";
import {
    SwitchERC20,
    HeavyTransferERC20,
    CostlyTransferERC20,
    LegacyERC721No165,
    CompanionPushERC721,
    MockHardwiredQUOTRON
} from "./mocks/RegressionMocks.sol";

/// @notice Regression tests for IMD re-audit job 1d1c1207-b400-4912-a0fa-d01af2e44141.
contract ShrinkReauditTest is Test {
    MockERC20 shrink;
    MockERC20 tok;
    MockERC721 eligible;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;

    address alice = address(0xA11CE);
    address mallory = address(0xBAD);
    address carol = address(0xCA401);
    address bob = address(0xB0B);

    uint256 constant T0 = 1_800_000_000;
    uint256 constant INK_BLOCK_GAS_LIMIT = 30_000_000;

    function setUp() public {
        vm.warp(T0);
        vm.roll(1_000_000);
        shrink = new MockERC20();
        tok = new MockERC20();
        eligible = new MockERC721();
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        address[] memory list = new address[](1);
        list[0] = address(eligible);
        streak = new ShrinkStreakVault(address(vault), address(0xC0FFEE), true, list);
        vault.bindStreakVault(address(streak));

        address[4] memory users = [alice, mallory, carol, bob];
        for (uint256 i; i < 4; i++) {
            shrink.mint(users[i], 100_000_000e18);
            tok.mint(users[i], 1_000_000e18);
            vm.startPrank(users[i]);
            shrink.approve(address(vault), type(uint256).max);
            tok.approve(address(vault), type(uint256).max);
            eligible.setApprovalForAll(address(vault), true);
            vm.stopPrank();
        }
    }

    function _erc721(address token, uint256 id) internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, token, id, 1);
    }

    function _erc20(address token, uint256 amt) internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, token, 0, amt);
    }

    // ============================================================ Finding #1 Critical

    function test_F1_BlindPackOwedNothingForEpochsBeforePoolClose() public {
        eligible.mint(alice, 1);
        eligible.mint(mallory, 2);

        ShrinkPackVault.Item[] memory a = _erc721(address(eligible), 1);
        vm.prank(alice);
        uint256 alicePack = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, a, 0);

        vm.startPrank(mallory);
        uint256 poolId = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("c"), mallory)), 30 days);
        vault.addBlindSlot(poolId, _erc721(address(eligible), 2));
        vault.openSales(poolId);
        uint256 blindPack = vault.buyBlindPack(poolId);
        vm.stopPrank();

        vm.deal(address(this), 100 ether);
        for (uint256 d; d < 10; d++) {
            streak.fundRewards{value: 1 ether}();
            vm.warp(T0 + (d + 1) * 1 days);
        }
        streak.sync();
        assertEq(streak.currentWeight(blindPack), 0, "open-pool blind pack has no weight");
        assertEq(streak.pendingRewards(blindPack), 0, "nothing owed before the pool closes");

        vm.prank(mallory);
        vault.closeBlindPool(poolId);

        assertEq(streak.pendingRewards(blindPack), 0, "blind pack paid for epochs it had no weight in");
        uint256 owed = streak.pendingRewards(alicePack) + streak.pendingRewards(blindPack);
        assertLe(owed, address(streak).balance, "streak vault owes more than it holds");
        assertApproxEqAbs(streak.pendingRewards(alicePack), 10 ether, 20, "honest holder keeps the ten funded epochs");

        vm.prank(mallory);
        vm.expectRevert(ShrinkStreakVault.NothingToClaim.selector);
        streak.claim(blindPack);

        uint256 before = alice.balance;
        vm.prank(alice);
        streak.claim(alicePack);
        assertGt(alice.balance - before, 9.9 ether, "alice is owed the ten funded epochs");
        assertGe(address(streak).balance, 0);
    }

    function test_F1_BlindPackEarnsOnlyAfterClose() public {
        eligible.mint(alice, 1);
        eligible.mint(mallory, 2);
        vm.prank(alice);
        uint256 alicePack =
            vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(eligible), 1), 0);

        vm.startPrank(mallory);
        uint256 poolId = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("c2"), mallory)), 30 days);
        vault.addBlindSlot(poolId, _erc721(address(eligible), 2));
        vault.openSales(poolId);
        uint256 blindPack = vault.buyBlindPack(poolId);
        vm.stopPrank();

        vm.deal(address(this), 20 ether);
        streak.fundRewards{value: 1 ether}();
        vm.warp(T0 + 1 days);
        streak.sync();
        vm.prank(mallory);
        vault.closeBlindPool(poolId);

        // next epoch: both packs have weight
        streak.fundRewards{value: 1 ether}();
        vm.warp(T0 + 2 days);
        streak.sync();

        uint256 pendingBlind = streak.pendingRewards(blindPack);
        uint256 pendingAlice = streak.pendingRewards(alicePack);
        assertGt(pendingBlind, 0, "blind pack earns after close");
        assertLe(pendingBlind + pendingAlice, address(streak).balance, "solvent after close + one epoch");
        // epoch 0 was alice-only (~1 ETH); epoch 1 split between two equal standard packs
        assertApproxEqAbs(pendingAlice, 1.5 ether, 0.01 ether);
        assertApproxEqAbs(pendingBlind, 0.5 ether, 0.01 ether);
    }

    // ============================================================ Finding #2 High

    function test_F2_CloseBlindPoolOf128PacksFitsInOneInkBlock() public {
        address creator = carol;
        address buyer = bob;
        vm.startPrank(creator);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256("g"), 1 days);
        for (uint256 i; i < 128; i++) {
            eligible.mint(creator, i + 1);
            vault.addBlindSlot(pool, _erc721(address(eligible), i + 1));
        }
        vault.openSales(pool);
        vm.stopPrank();
        vm.startPrank(buyer);
        for (uint256 i; i < 128; i++) {
            vault.buyBlindPack(pool);
        }
        vm.stopPrank();

        vm.prank(creator);
        uint256 g = gasleft();
        vault.closeBlindPool(pool);
        uint256 used = g - gasleft();
        emit log_named_uint("closeBlindPool gas for 128 packs / 128 one-NFT slots", used);
        assertLe(used, 16_777_216, "closeBlindPool chunk does not fit in the Ink per-tx cap");
        while (!vault.closeComplete(pool)) {
            vault.continueBlindPoolClose(pool);
        }
        (,,,,,,,,, bool closed,) = vault.pools(pool);
        assertTrue(closed);
    }

    // ============================================================ Finding #3 Medium

    function test_F3_CuratorCannotRerollExpiredUnpinnedEntropy() public {
        bytes32 secret = "s3";
        vm.prank(carol);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(secret, carol)), 1 hours);
        tok.mint(carol, 1e18);
        vm.prank(carol);
        vault.addBlindSlot(pool, _erc20(address(tok), 1e18));
        vm.prank(carol);
        vault.openSales(pool);
        vm.prank(alice);
        vault.buyBlindPack(pool);
        vm.prank(carol);
        vault.closeBlindPool(pool);
        (, uint64 entBlock,,,,,,,,,) = vault.poolExt(pool);
        assertEq(entBlock, 1_000_005);

        vm.roll(1_000_300);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.EntropyExpired.selector);
        vault.revealBlindPool(pool, secret);
        (, uint64 entAfter,,,,,,,,,) = vault.poolExt(pool);
        assertEq(entAfter, entBlock, "no fresh entropy block");
        (,,,,,,,,,, bool revealed) = vault.pools(pool);
        assertFalse(revealed);

        vm.roll(1_000_600);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.EntropyExpired.selector);
        vault.revealBlindPool(pool, secret);
    }

    function test_F3_FallbackSeedIndependentOfPinnedCloseEntropy() public {
        bytes32 secret = "s3b";
        vm.prank(carol);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(secret, carol)), 1 hours);
        vm.prank(carol);
        vault.addBlindSlot(pool, _erc20(address(tok), 1e18));
        vm.prank(carol);
        vault.openSales(pool);
        vm.prank(alice);
        uint256 pack = vault.buyBlindPack(pool);
        vm.prank(carol);
        vault.closeBlindPool(pool);
        vm.roll(block.number + 6);
        vault.pinEntropy(pool);
        (,,,,,, bool pinned, bytes32 pinnedHash,,,) = vault.poolExt(pool);
        assertTrue(pinned);

        bytes32 seedReveal = keccak256(abi.encode(secret, pool, pinnedHash));
        vm.warp(block.timestamp + 1 hours + 1 days + 1);
        vault.finalizeBlindPoolFallback(pool);
        (,,, uint64 arm, uint64 fbEnt,,,,,,) = vault.poolExt(pool);
        vm.roll(uint256(fbEnt) + 1);
        vault.finalizeBlindPoolFallback(pool);
        (,, bytes32 seed,,,,,,,,) = vault.pools(pool);
        bytes32 seedFallback = keccak256(abi.encode(blockhash(fbEnt), pool, keccak256(abi.encode(secret, carol)), bytes32(0)));
        assertEq(seed, seedFallback);
        assertTrue(seed != seedReveal, "fallback seed is not the curator reveal seed");
        arm; // silence unused in case
        vm.prank(alice);
        vault.ripSeal(pack);
        assertTrue(nft.ownerOf(pack) == alice);
    }

    // ============================================================ Finding #4 Medium

    function test_F4_CannotAddSlotsAfterPackSoldOrDeadline() public {
        vm.prank(carol);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("s4"), carol)), 1 hours);
        eligible.mint(carol, 7);
        vm.prank(carol);
        vault.addBlindSlot(pool, _erc721(address(eligible), 7));
        vm.prank(carol);
        vault.openSales(pool);
        vm.prank(alice);
        uint256 pack = vault.buyBlindPack(pool);

        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.SalesStarted.selector);
        vault.addBlindSlot(pool, _erc20(address(tok), 1));

        vm.warp(block.timestamp + 2 hours);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.SalesStarted.selector);
        vault.addBlindSlot(pool, _erc20(address(tok), 1));

        vm.prank(carol);
        vault.closeBlindPool(pool);
        vm.roll(block.number + 6);
        vm.prank(carol);
        vault.revealBlindPool(pool, bytes32("s4"));
        vm.prank(alice);
        vault.ripSeal(pack);
        assertEq(eligible.ownerOf(7), alice, "buyer receives the only slot that existed at purchase");
    }

    function test_F4_CannotAddSlotsAfterSalesDeadlineEvenWithNoSales() public {
        vm.prank(carol);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256("s4b"), 1 hours);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.RevealExpired.selector);
        vault.addBlindSlot(pool, _erc20(address(tok), 1e18));
    }

    // ============================================================ Finding #5 Medium

    function test_F5_HeavyItemRecoverableWithFullGasAfterPartialRip() public {
        HeavyTransferERC20 heavy = new HeavyTransferERC20();
        heavy.mint(alice, 20e18);
        vm.prank(alice);
        heavy.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        uint256 p1 = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc20(address(heavy), 10e18), 0
        );
        vm.prank(alice);
        uint256 p2 = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc20(address(heavy), 10e18), 0
        );

        vm.prank(alice);
        vault.ripSeal(p1);
        assertEq(heavy.balanceOf(alice), 10e18, "uncapped ripSeal can deliver the heavy item");

        vm.prank(alice);
        vault.ripSealPartial(p2);
        assertEq(vault.pendingItemCount(p2), 1, "capped partial rip cannot deliver >400k transfer");

        uint256[] memory idx = new uint256[](1);
        idx[0] = 0;
        vm.prank(alice);
        vault.releaseItems{gas: 20_000_000}(p2, idx);
        assertEq(vault.pendingItemCount(p2), 1, "capped retry still fails");

        vm.prank(alice);
        vault.releaseItemFullGas(p2, 0, alice);
        assertEq(vault.pendingItemCount(p2), 0);
        assertEq(heavy.balanceOf(alice), 20e18, "ripper collects the heavy item by paying the gas");
    }

    function test_F5_RipperCanRedirectFullGasRelease() public {
        SwitchERC20 bad = new SwitchERC20();
        bad.mint(alice, 10e18);
        vm.prank(alice);
        bad.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        uint256 id = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc20(address(bad), 10e18), 0
        );
        bad.setBlocked(true);
        vm.prank(alice);
        vault.ripSealPartial(id);
        assertEq(vault.pendingItemCount(id), 1);
        bad.setBlocked(false);
        vm.prank(alice);
        vault.releaseItemFullGas(id, 0, bob);
        assertEq(bad.balanceOf(bob), 10e18);
        assertEq(vault.pendingItemCount(id), 0);
    }

    // ============================================================ Finding #6 Low

    function test_F6_ReleaseItemsRevertsWhenGasStarved() public {
        CostlyTransferERC20 c = new CostlyTransferERC20();
        c.mint(alice, 10e18);
        vm.prank(alice);
        c.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        uint256 id = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc20(address(c), 10e18), 0
        );
        c.setPaused(true);
        vm.prank(alice);
        vault.ripSealPartial(id);
        assertEq(vault.pendingItemCount(id), 1);
        c.setPaused(false);

        uint256[] memory idx = new uint256[](1);
        idx[0] = 0;
        bool sawSuccessSkip;
        bool delivered;
        for (uint256 gasLimit = 200_000; gasLimit <= 480_000; gasLimit += 10_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            try vault.releaseItems{gas: gasLimit}(id, idx) {
                if (vault.pendingItemCount(id) == 1 && c.balanceOf(alice) == 0) sawSuccessSkip = true;
                if (vault.pendingItemCount(id) == 0) delivered = true;
            } catch {}
            vm.revertToState(snap);
        }
        assertFalse(sawSuccessSkip, "starved releaseItems must not succeed with the item skipped");

        vm.prank(alice);
        vault.releaseItems(id, idx);
        assertEq(vault.pendingItemCount(id), 0);
        delivered;
    }

    // ============================================================ Finding #8 Low

    function test_F8_ClaimAdvancesPast400ZeroEpochs() public {
        eligible.mint(alice, 1);
        vm.prank(alice);
        uint256 pack =
            vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(eligible), 1), 0);

        vm.warp(T0 + 401 days);
        streak.sync();
        streak.sync();
        vm.deal(address(this), 2 ether);
        streak.fundRewards{value: 1 ether}();
        vm.warp(T0 + 402 days);
        streak.sync();

        assertGt(streak.pendingRewards(pack), 0.9 ether, "pendingRewards sees the funded epoch past 400 zeros");

        vm.prank(alice);
        uint256 first = streak.claim(pack);
        assertEq(first, 0, "first claim persists progress through zero epochs");
        vm.prank(alice);
        uint256 second = streak.claim(pack);
        assertApproxEqAbs(second, 1 ether, 10, "later claim pays the funded epoch");
    }

    // ============================================================ Finding #14 Low

    function test_F14_SurplusRecoveryPartialWhenOneItemFails() public {
        SwitchERC20 bad = new SwitchERC20();
        bad.mint(carol, 100e18);
        vm.prank(carol);
        bad.approve(address(vault), type(uint256).max);
        eligible.mint(carol, 50);
        eligible.mint(carol, 51);

        vm.prank(carol);
        uint256 pool = vault.createBlindPool(ShrinkPackVault.SealTier.BlindBooster, keccak256(abi.encode(bytes32("f14"), carol)), 1 hours);

        ShrinkPackVault.Item[] memory s0 = new ShrinkPackVault.Item[](2);
        s0[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(bad), 0, 50e18);
        s0[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(eligible), 50, 1);
        ShrinkPackVault.Item[] memory s1 = new ShrinkPackVault.Item[](2);
        s1[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(bad), 0, 50e18);
        s1[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(eligible), 51, 1);
        vm.startPrank(carol);
        vault.addBlindSlot(pool, s0);
        vault.addBlindSlot(pool, s1);
        vault.openSales(pool);
        vm.stopPrank();

        vm.prank(alice);
        vault.buyBlindPack(pool);
        vm.prank(carol);
        vault.closeBlindPool(pool);
        vm.roll(block.number + 6);
        vm.prank(carol);
        vault.revealBlindPool(pool, bytes32("f14"));

        bad.setBlocked(true);
        uint256[] memory pos = new uint256[](1);
        pos[0] = 1;
        vm.prank(carol);
        vault.recoverSurplusSlots(pool, pos);

        // one of the two slots is surplus; its NFT should have been recovered even though the ERC-20 failed
        bool got50 = eligible.ownerOf(50) == carol;
        bool got51 = eligible.ownerOf(51) == carol;
        assertTrue(got50 || got51, "failing ERC-20 must not lock the surplus NFT");
        assertEq(bad.balanceOf(carol), 0);

        bad.setBlocked(false);
        vm.prank(carol);
        vault.recoverSurplusSlots(pool, pos);
        assertEq(bad.balanceOf(carol), 50e18, "retry recovers the previously failing item");
    }

    // ============================================================ Finding #15 Low

    function test_F15_CompanionNftDuringPullIsStagedNotStranded() public {
        MockERC721 companion = new MockERC721();
        CompanionPushERC721 main = new CompanionPushERC721();
        main.mint(alice, 1);
        companion.mint(address(main), 77);
        companion.mint(address(main), 78);
        main.configure(address(companion), address(vault), 77);
        vm.prank(address(main));
        companion.setApprovalForAll(address(main), true);
        // vault pull path: alice owns main #1
        vm.prank(alice);
        main.setApprovalForAll(address(vault), true);

        vm.prank(alice);
        uint256 pack = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(main), 1), 0
        );
        pack;
        assertEq(companion.ownerOf(77), address(vault));
        assertEq(vault.stagedERC721Owner(address(companion), 77), address(main), "companion push staged to its sender");

        // control: same push outside a pull is staged
        vm.prank(address(main));
        companion.safeTransferFrom(address(main), address(vault), 78);
        assertEq(vault.stagedERC721Owner(address(companion), 78), address(main));
    }

    // ============================================================ Finding #16 Low

    function test_F16_NonErc165NftPassedAsErc20Rejected() public {
        LegacyERC721No165 leg = new LegacyERC721No165();
        leg.mint(alice, 5);
        vm.prank(alice);
        leg.setApprovalForAll(address(vault), true);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.BadItem.selector);
        vault.sealPack(
            ShrinkPackVault.SealTier.Standard,
            ShrinkPackVault.PackMode.OpenContents,
            _erc20(address(leg), 5),
            0
        );
        assertEq(leg.ownerOf(5), alice);
    }

    // ============================================================ Finding #17 Low

    function test_F17_NonHardwiredQuotronNotEligible() public {
        address HQ = vault.HARDWIRED_QUOTRONS();
        vm.etch(HQ, address(new MockHardwiredQUOTRON()).code);
        // redeploy streak with HQ allowlisted
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        address[] memory list = new address[](1);
        list[0] = HQ;
        streak = new ShrinkStreakVault(address(vault), address(this), true, list);
        vault.bindStreakVault(address(streak));
        vm.etch(HQ, address(new MockHardwiredQUOTRON()).code);

        shrink.mint(alice, 1_000_000e18);
        vm.prank(alice);
        shrink.approve(address(vault), type(uint256).max);

        MockHardwiredQUOTRON(HQ).mint(alice, 3);
        MockHardwiredQUOTRON(HQ).setNotHardwired(3, true);
        vm.prank(alice);
        MockHardwiredQUOTRON(HQ).setApprovalForAll(address(vault), true);
        vm.prank(alice);
        uint256 weak = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(HQ, 3), 0
        );
        assertEq(vault.streakProfileBps(weak), 0, "non-hardwired terminal is not eligible");

        MockHardwiredQUOTRON(HQ).mint(alice, 1);
        vm.prank(alice);
        uint256 hard = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(HQ, 1), 0
        );
        assertEq(vault.streakProfileBps(hard), 10_000, "hardwired terminal is eligible");
    }
}
