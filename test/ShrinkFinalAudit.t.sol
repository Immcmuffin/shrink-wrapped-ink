// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {MockERC20, MockERC721} from "./mocks/Mocks.sol";
import {LooseFromERC721, BurningHardwiredQUOTRON, NonReceiverCurator} from "./mocks/RegressionMocks.sol";

/// @notice Regression tests for IMD re-audit job 676657c6-ea23-41d0-9132-7d81e4152325.
contract ShrinkFinalAuditTest is Test {
    MockERC20 shrink;
    MockERC20 tok;
    MockERC721 nft721;
    ShrinkPackVault vault;
    ShrinkSealNFT seal;
    ShrinkStreakVault streak;

    address curator = address(0xC0);
    address buyer = address(0xB0);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    uint256 constant T0 = 1_800_000_000;
    uint256 constant INK_TX_GAS_CAP = 16_777_216;
    uint256 constant COLD_GAS_BUDGET = 12_000_000;

    function setUp() public {
        vm.warp(T0);
        vm.roll(1_000_000);
        shrink = new MockERC20();
        tok = new MockERC20();
        nft721 = new MockERC721();
        vault = new ShrinkPackVault(address(shrink));
        seal = vault.nft();
        address[] memory list = new address[](1);
        list[0] = address(nft721);
        streak = new ShrinkStreakVault(address(vault), address(0xC0FFEE), true, list);
        vault.bindStreakVault(address(streak));

        address[4] memory users = [curator, buyer, alice, bob];
        for (uint256 i; i < 4; i++) {
            shrink.mint(users[i], 1_000_000_000e18);
            tok.mint(users[i], 1_000_000e18);
            vm.startPrank(users[i]);
            shrink.approve(address(vault), type(uint256).max);
            tok.approve(address(vault), type(uint256).max);
            nft721.setApprovalForAll(address(vault), true);
            vm.stopPrank();
        }
    }

    function _erc721(address token, uint256 id) internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, token, id, 1);
    }

    function _erc20(uint256 amt) internal view returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, address(tok), 0, amt);
    }

    function _finishClose(uint256 poolId) internal {
        while (!vault.closeComplete(poolId)) {
            vault.continueBlindPoolClose(poolId);
        }
    }

    function _coolProtocol() internal {
        vm.cool(address(vault));
        vm.cool(address(streak));
        vm.cool(address(seal));
        vm.cool(address(shrink));
        vm.cool(address(tok));
        vm.cool(address(nft721));
    }

    function _stockStandard(uint256 poolId, uint256 slots, uint256 idStart) internal {
        vm.startPrank(curator);
        for (uint256 i; i < slots; i++) {
            nft721.mint(curator, idStart + i);
            vault.addBlindSlot(poolId, _erc721(address(nft721), idStart + i));
        }
        vault.openSales(poolId);
        vm.stopPrank();
    }

    // ============================================================ Finding #1 High

    function test_F1_MaxPoolCloseChunksStayUnderInkTxCapWithColdStorage() public {
        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f1"), curator)), 30 days
        );
        uint256 slots = vault.MAX_POOL_PACKS();
        _stockStandard(pool, slots, 1);
        vm.startPrank(buyer);
        for (uint256 i; i < slots; i++) {
            vault.buyBlindPack(pool);
        }
        vm.stopPrank();

        _coolProtocol();
        vm.prank(curator);
        uint256 g = gasleft();
        vault.closeBlindPool{gas: INK_TX_GAS_CAP}(pool);
        uint256 closeGas = g - gasleft();
        emit log_named_uint("cold closeBlindPool gas, 1024-pack Standard pool", closeGas);
        assertLt(closeGas, COLD_GAS_BUDGET, "closeBlindPool chunk exceeds cold-storage budget");
        assertLt(closeGas, INK_TX_GAS_CAP, "closeBlindPool chunk exceeds Ink per-tx cap");

        uint256 worstContinue;
        uint256 chunks = 1;
        while (!vault.closeComplete(pool)) {
            _coolProtocol();
            g = gasleft();
            vault.continueBlindPoolClose{gas: INK_TX_GAS_CAP}(pool);
            uint256 used = g - gasleft();
            if (used > worstContinue) worstContinue = used;
            chunks++;
        }
        emit log_named_uint("worst cold continueBlindPoolClose gas", worstContinue);
        emit log_named_uint("close chunks including closeBlindPool", chunks);
        assertLt(worstContinue, COLD_GAS_BUDGET, "continueBlindPoolClose exceeds cold-storage budget");
        assertTrue(vault.closeComplete(pool));
        (,,,,,,,,, bool closed,) = vault.pools(pool);
        assertTrue(closed);
    }

    function test_F1_CollectorSlabMaxItemsCloseChunkStaysUnderCap() public {
        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.CollectorSlab, keccak256(abi.encode(bytes32("f1b"), curator)), 30 days
        );
        uint256 slots = 16;
        uint256 nextId = 10_000;
        vm.startPrank(curator);
        for (uint256 s; s < slots; s++) {
            ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](12);
            for (uint256 k; k < 12; k++) {
                nft721.mint(curator, nextId);
                items[k] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(nft721), nextId, 1);
                nextId++;
            }
            vault.addBlindSlot(pool, items);
        }
        vault.openSales(pool);
        vm.stopPrank();
        vm.startPrank(buyer);
        for (uint256 i; i < slots; i++) vault.buyBlindPack(pool);
        vm.stopPrank();

        _coolProtocol();
        vm.prank(curator);
        uint256 g = gasleft();
        vault.closeBlindPool{gas: INK_TX_GAS_CAP}(pool);
        uint256 used = g - gasleft();
        emit log_named_uint("cold closeBlindPool gas, 16x12 Collector Slab", used);
        assertLt(used, COLD_GAS_BUDGET);
        _finishClose(pool);
        assertTrue(vault.closeComplete(pool));
    }

    // ============================================================ Finding #2 Medium

    function test_F2_CloseCostIndependentOfFundedEpochsSincePurchase() public {
        nft721.mint(alice, 1);
        vm.prank(alice);
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(nft721), 1), 0);

        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f2"), curator)), 30 days
        );
        _stockStandard(pool, 8, 100);
        vm.startPrank(buyer);
        uint256[] memory packs = new uint256[](8);
        for (uint256 i; i < 8; i++) packs[i] = vault.buyBlindPack(pool);
        vm.stopPrank();

        vm.deal(address(this), 400 ether);
        for (uint256 d; d < 365; d++) {
            streak.fundRewards{value: 1 ether}();
            vm.warp(T0 + (d + 1) * 1 days);
        }
        streak.sync();
        assertEq(streak.closedEpochs(), 365);

        _coolProtocol();
        vm.prank(curator);
        uint256 g = gasleft();
        vault.closeBlindPool{gas: INK_TX_GAS_CAP}(pool);
        uint256 used = g - gasleft();
        emit log_named_uint("cold closeBlindPool after 365 funded epochs", used);
        assertLt(used, COLD_GAS_BUDGET, "close after 365 epochs exceeded cold-storage budget");
        _finishClose(pool);

        for (uint256 i; i < 8; i++) {
            assertEq(streak.pendingRewards(packs[i]), 0, "blind pack paid for pre-close epochs");
            (,, uint64 nextEpoch,,,,,,,) = streak.packs(packs[i]);
            assertEq(nextEpoch, streak.closedEpochs(), "nextEpoch jumps to close epoch");
        }
        assertLe(streak.pendingRewards(packs[0]) + streak.pendingRewards(1), address(streak).balance);
    }

    function test_F2_BlindPacksEarnOnlyAfterCloseAndVaultStaysSolvent() public {
        nft721.mint(alice, 1);
        vm.prank(alice);
        uint256 openPack =
            vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(nft721), 1), 0);

        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f2b"), curator)), 30 days
        );
        _stockStandard(pool, 2, 200);
        vm.startPrank(buyer);
        uint256 b1 = vault.buyBlindPack(pool);
        uint256 b2 = vault.buyBlindPack(pool);
        vm.stopPrank();

        vm.deal(address(this), 20 ether);
        for (uint256 d; d < 10; d++) {
            streak.fundRewards{value: 1 ether}();
            vm.warp(T0 + (d + 1) * 1 days);
        }
        streak.sync();
        vm.prank(curator);
        vault.closeBlindPool(pool);
        _finishClose(pool);
        assertEq(streak.pendingRewards(b1), 0);
        assertEq(streak.pendingRewards(b2), 0);

        for (uint256 d; 10 + d < 15; d++) {
            streak.fundRewards{value: 1 ether}();
            vm.warp(T0 + (11 + d) * 1 days);
        }
        streak.sync();

        uint256 owed = streak.pendingRewards(openPack) + streak.pendingRewards(b1) + streak.pendingRewards(b2);
        assertLe(owed, address(streak).balance, "streak vault owes more than it holds");
        vm.prank(alice);
        streak.claim(openPack);
        vm.prank(buyer);
        streak.claim(b1);
        vm.prank(buyer);
        streak.claim(b2);
        assertLe(streak.totalClaimed(), streak.totalFunded());
    }

    // ============================================================ Finding #3 Medium

    function test_F3_CuratorFinishesStockingBeforeAnyoneCanBuy() public {
        vm.startPrank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f3"), curator)), 7 days
        );
        nft721.mint(curator, 1);
        vault.addBlindSlot(pool, _erc721(address(nft721), 1));
        vm.stopPrank();

        vm.prank(buyer);
        vm.expectRevert(ShrinkPackVault.SalesNotOpen.selector);
        vault.buyBlindPack(pool);

        nft721.mint(curator, 2);
        vm.prank(curator);
        vault.addBlindSlot(pool, _erc721(address(nft721), 2));
        (,,,,,, uint32 slotCount,,,,) = vault.pools(pool);
        assertEq(slotCount, 2, "curator finished stocking");

        vm.prank(curator);
        vault.openSales(pool);
        nft721.mint(curator, 3);
        vm.prank(curator);
        vm.expectRevert(ShrinkPackVault.SalesStarted.selector);
        vault.addBlindSlot(pool, _erc721(address(nft721), 3));

        vm.prank(buyer);
        vault.buyBlindPack(pool);
    }

    // ============================================================ Finding #4 Low

    function test_F4_PinnedFallbackEntropySurvivesSkippedWindow() public {
        bytes32 secret = "f4";
        vm.prank(curator);
        uint256 pool =
            vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(secret, curator)), 1 hours);
        vm.prank(curator);
        vault.addBlindSlot(pool, _erc20(1e18));
        vm.prank(curator);
        vault.openSales(pool);
        vm.prank(buyer);
        vault.buyBlindPack(pool);
        vm.prank(curator);
        vault.closeBlindPool(pool);
        _finishClose(pool);

        vm.warp(block.timestamp + 1 hours + 1 days + 1);
        vault.finalizeBlindPoolFallback(pool);
        (,,, uint64 arm, uint64 fbEnt,,,,,,) = vault.poolExt(pool);
        vm.roll(uint256(fbEnt) + 1);
        vault.pinFallbackEntropy(pool);
        (,,,,,, bool pinned, bytes32 pinnedHash) = vault.poolClose(pool);
        assertTrue(pinned);
        assertEq(pinnedHash, blockhash(fbEnt));

        vm.roll(block.number + 20_000);
        vault.finalizeBlindPoolFallback(pool);
        (,,,,,,,,,, bool revealed) = vault.pools(pool);
        assertTrue(revealed, "pinned fallback entropy finalizes after the history window");
        (,, bytes32 seed,,,,,,,,) = vault.pools(pool);
        (,,,,,,,,,, bytes32 mix) = vault.poolExt(pool);
        assertEq(seed, keccak256(abi.encode(pinnedHash, pool, keccak256(abi.encode(secret, curator)), mix)));
        arm;
    }

    // ============================================================ Finding #5 Low

    function test_F5_HighIndexRipStaysUnderCapAfterPermissionlessShuffle() public {
        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f5"), curator)), 30 days
        );
        uint256 slots = vault.MAX_POOL_PACKS();
        _stockStandard(pool, slots, 50_000);
        vm.startPrank(buyer);
        uint256 lastPack;
        for (uint256 i; i < slots; i++) lastPack = vault.buyBlindPack(pool);
        vm.stopPrank();

        vm.prank(curator);
        vault.closeBlindPool(pool);
        _finishClose(pool);
        vm.roll(block.number + 6);
        vm.prank(curator);
        vault.revealBlindPool(pool, bytes32("f5"));

        vm.prank(buyer);
        vm.expectRevert(ShrinkPackVault.ShuffleNotReady.selector);
        vault.ripSeal(lastPack);

        uint256 worstAdvance;
        while (vault.fyProgress(pool) < slots) {
            _coolProtocol();
            uint256 gAdv = gasleft();
            vault.advanceShuffle{gas: INK_TX_GAS_CAP}(pool, vault.MAX_SHUFFLE_STEPS());
            uint256 used = gAdv - gasleft();
            if (used > worstAdvance) worstAdvance = used;
        }
        emit log_named_uint("worst cold advanceShuffle gas", worstAdvance);
        assertLt(worstAdvance, COLD_GAS_BUDGET, "advanceShuffle exceeds cold-storage budget");

        _coolProtocol();
        vm.prank(buyer);
        uint256 g = gasleft();
        vault.ripSeal{gas: INK_TX_GAS_CAP}(lastPack);
        uint256 ripGas = g - gasleft();
        emit log_named_uint("cold high-index rip after shuffle advanced", ripGas);
        assertLt(ripGas, COLD_GAS_BUDGET, "high-index rip exceeds cold-storage budget");
        assertTrue(seal.ownerOf(lastPack) == buyer);
    }

    // ============================================================ Finding #6 Low

    function test_F6_SurplusFullGasRecoveryCanNameRecipient() public {
        NonReceiverCurator c = new NonReceiverCurator(vault);
        shrink.mint(address(c), 1_000_000e18);
        vm.prank(address(c));
        shrink.approve(address(vault), type(uint256).max);
        nft721.mint(address(c), 7);
        nft721.mint(address(c), 8);
        nft721.mint(address(c), 9);
        vm.prank(address(c));
        nft721.setApprovalForAll(address(vault), true);

        bytes32 secret = "f6";
        uint256 pool = c.open(keccak256(abi.encode(secret, address(c))));
        c.add(pool, _erc721(address(nft721), 7));
        c.add(pool, _erc721(address(nft721), 8));
        c.add(pool, _erc721(address(nft721), 9));
        c.openSales(pool);
        vm.prank(buyer);
        vault.buyBlindPack(pool);
        c.close(pool);
        _finishClose(pool);
        vm.roll(block.number + 6);
        c.reveal(pool, secret);

        uint256[] memory pos = new uint256[](2);
        pos[0] = 1;
        pos[1] = 2;
        vm.prank(address(c));
        vault.recoverSurplusSlots(pool, pos);
        assertTrue(
            nft721.ownerOf(7) == address(vault) || nft721.ownerOf(8) == address(vault) || nft721.ownerOf(9) == address(vault),
            "capped recovery to a non-receiver curator leaves surplus in the vault"
        );

        vm.startPrank(address(c));
        vault.recoverSurplusItemFullGas(pool, 1, 0, bob);
        vault.recoverSurplusItemFullGas(pool, 2, 0, bob);
        vm.stopPrank();
        uint256 withBob = (nft721.ownerOf(7) == bob ? 1 : 0) + (nft721.ownerOf(8) == bob ? 1 : 0)
            + (nft721.ownerOf(9) == bob ? 1 : 0);
        assertEq(withBob, 2, "creator redirected both surplus NFTs to a receiver");
    }

    // ============================================================ Finding #7 Low

    function test_F7_LooseFromErc721CannotResealVaultOwnedNft() public {
        LooseFromERC721 loose = new LooseFromERC721();
        loose.mint(alice, 1);
        vm.prank(alice);
        loose.setApprovalForAll(address(vault), true);
        vm.prank(alice);
        uint256 packA = vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(loose), 1), 0
        );
        packA;
        assertEq(loose.ownerOf(1), address(vault));

        shrink.mint(bob, 1_000_000e18);
        vm.prank(bob);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.BadItem.selector);
        vault.sealPack(
            ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _erc721(address(loose), 1), 0
        );
        assertEq(loose.ownerOf(1), address(vault), "vault still holds the original sealed NFT");
    }

    // ============================================================ Finding #8 Info

    function test_F8_BurningHardwiredProbeDoesNotBrickClose() public {
        address HQ = vault.HARDWIRED_QUOTRONS();
        vm.etch(HQ, address(new BurningHardwiredQUOTRON()).code);
        vault = new ShrinkPackVault(address(shrink));
        seal = vault.nft();
        address[] memory list = new address[](2);
        list[0] = HQ;
        list[1] = address(nft721);
        streak = new ShrinkStreakVault(address(vault), address(this), true, list);
        vault.bindStreakVault(address(streak));
        vm.etch(HQ, address(new BurningHardwiredQUOTRON()).code);

        shrink.mint(curator, 1_000_000_000e18);
        shrink.mint(buyer, 1_000_000_000e18);
        vm.prank(curator);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(buyer);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(curator);
        nft721.setApprovalForAll(address(vault), true);

        BurningHardwiredQUOTRON(HQ).mint(curator, 1);
        vm.prank(curator);
        BurningHardwiredQUOTRON(HQ).setApprovalForAll(address(vault), true);

        vm.prank(curator);
        uint256 pool = vault.createBlindPool(
            ShrinkPackVault.SealTier.Standard, keccak256(abi.encode(bytes32("f8"), curator)), 1 days
        );
        vm.prank(curator);
        vault.addBlindSlot(pool, _erc721(HQ, 1));
        vm.startPrank(curator);
        for (uint256 i; i < 7; i++) {
            nft721.mint(curator, 300 + i);
            vault.addBlindSlot(pool, _erc721(address(nft721), 300 + i));
        }
        vault.openSales(pool);
        vm.stopPrank();
        vm.startPrank(buyer);
        for (uint256 i; i < 8; i++) vault.buyBlindPack(pool);
        vm.stopPrank();

        BurningHardwiredQUOTRON(HQ).setBurn(true);
        vm.prank(curator);
        uint256 g = gasleft();
        vault.closeBlindPool{gas: INK_TX_GAS_CAP}(pool);
        uint256 used = g - gasleft();
        emit log_named_uint("closeBlindPool gas with burning hardwiredOwnerOf", used);
        _finishClose(pool);
        assertTrue(vault.closeComplete(pool), "burning probe must not brick close");
        assertLt(used, INK_TX_GAS_CAP);
    }
}
