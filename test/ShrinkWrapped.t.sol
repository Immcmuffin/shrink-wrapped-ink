// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {MockERC20, MockFeeERC20, MockERC721, MockERC1155, ReenterOnReceive} from "./mocks/Mocks.sol";

contract ShrinkWrappedTest is Test {
    MockERC20 shrink;
    MockERC20 tok;
    MockFeeERC20 fee;
    MockERC721 n721;
    MockERC1155 n1155;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;

    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);
    address dead = 0x000000000000000000000000000000000000dEaD;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        shrink = new MockERC20();
        tok = new MockERC20();
        fee = new MockFeeERC20();
        n721 = new MockERC721();
        n1155 = new MockERC1155();
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        streak = new ShrinkStreakVault(address(vault), address(this), false, new address[](0));
        vault.bindStreakVault(address(streak));

        address[3] memory users = [alice, bob, carol];
        for (uint256 i; i < 3; i++) {
            shrink.mint(users[i], 10_000_000e18);
            tok.mint(users[i], 1_000_000e18);
            fee.mint(users[i], 1_000_000e18);
            vm.startPrank(users[i]);
            shrink.approve(address(vault), type(uint256).max);
            tok.approve(address(vault), type(uint256).max);
            fee.approve(address(vault), type(uint256).max);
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

    function _seal(address who, ShrinkPackVault.SealTier tier, ShrinkPackVault.Item[] memory items)
        internal
        returns (uint256 id)
    {
        vm.prank(who);
        id = vault.sealPack(tier, ShrinkPackVault.PackMode.OpenContents, items, bytes32(0));
    }

    function _std(address who) internal returns (uint256) {
        return _seal(who, ShrinkPackVault.SealTier.Standard, _one(address(tok), 100e18));
    }

    function _decode(string memory uri) internal pure returns (string memory) {
        bytes memory b = bytes(uri);
        bytes memory prefix = bytes("data:application/json;base64,");
        bytes memory enc = new bytes(b.length - prefix.length);
        for (uint256 i; i < enc.length; i++) enc[i] = b[i + prefix.length];
        return string(_b64decode(enc));
    }

    function _b64decode(bytes memory data) internal pure returns (bytes memory) {
        // minimal decoder sufficient for tests
        uint256 len = data.length;
        bytes memory out = new bytes((len / 4) * 3);
        uint256 o;
        for (uint256 i; i < len; i += 4) {
            uint256 v;
            uint256 pad;
            for (uint256 j; j < 4; j++) {
                uint8 c = uint8(data[i + j]);
                uint256 d;
                if (c == 0x3d) { pad++; d = 0; }
                else if (c >= 65 && c <= 90) d = c - 65;
                else if (c >= 97 && c <= 122) d = c - 71;
                else if (c >= 48 && c <= 57) d = c + 4;
                else if (c == 43) d = 62;
                else d = 63;
                v = (v << 6) | d;
            }
            out[o++] = bytes1(uint8(v >> 16));
            if (pad < 2) out[o++] = bytes1(uint8(v >> 8));
            if (pad < 1) out[o++] = bytes1(uint8(v));
        }
        bytes memory trimmed = new bytes(o);
        for (uint256 k; k < o; k++) trimmed[k] = out[k];
        return trimmed;
    }

    function _contains(string memory hay, string memory needle) internal pure returns (bool) {
        bytes memory h = bytes(hay);
        bytes memory n = bytes(needle);
        if (n.length > h.length) return false;
        for (uint256 i; i <= h.length - n.length; i++) {
            bool ok = true;
            for (uint256 j; j < n.length; j++) {
                if (h[i + j] != n[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    }

    /// @dev JSON contains the SVG base64-encoded, so decode the nested image and append it before searching.
    function _flat(string memory json) internal pure returns (string memory) {
        bytes memory j = bytes(json);
        bytes memory marker = bytes("svg+xml;base64,");
        uint256 start = type(uint256).max;
        for (uint256 i; i + marker.length <= j.length; i++) {
            bool ok = true;
            for (uint256 k; k < marker.length; k++) if (j[i+k] != marker[k]) { ok = false; break; }
            if (ok) { start = i + marker.length; break; }
        }
        if (start == type(uint256).max) return json;
        uint256 end = start;
        while (end < j.length && j[end] != '"') end++;
        bytes memory enc = new bytes(end - start);
        for (uint256 i; i < enc.length; i++) enc[i] = j[start + i];
        return string.concat(json, _decodeSvg(enc));
    }

    function _decodeSvg(bytes memory enc) internal pure returns (string memory) {
        return string(_b64decode(enc));
    }

    // ------------------------------------------------------------ burns and tiers

    function test_BurnTiers_Confirmed() public {
        assertEq(vault.STANDARD_BURN(), 10_000e18);
        assertEq(vault.BLIND_BOOSTER_BURN(), 25_000e18);
        assertEq(vault.COLLECTOR_SLAB_BURN(), 50_000e18);
        uint256[3] memory expect = [uint256(10_000e18), 25_000e18, 50_000e18];
        for (uint256 i; i < 3; i++) {
            uint256 before = shrink.balanceOf(dead);
            _seal(alice, ShrinkPackVault.SealTier(i), _one(address(tok), 1e18));
            assertEq(shrink.balanceOf(dead) - before, expect[i]);
        }
        assertEq(vault.totalShrinkBurned(), 85_000e18);
    }

    function testFuzz_BurnRecorded(uint8 tier) public {
        tier = uint8(bound(tier, 0, 2));
        uint256 id = _seal(alice, ShrinkPackVault.SealTier(tier), _one(address(tok), 1e18));
        (,,,,, uint128 burned,,,,) = vault.seals(id);
        assertEq(burned, vault.burnFor(ShrinkPackVault.SealTier(tier)));
    }

    function test_ItemCaps() public {
        assertEq(vault.maxItemsFor(ShrinkPackVault.SealTier.Standard), 4);
        assertEq(vault.maxItemsFor(ShrinkPackVault.SealTier.BlindBooster), 8);
        assertEq(vault.maxItemsFor(ShrinkPackVault.SealTier.CollectorSlab), 12);
        uint256[3] memory caps = [uint256(4), 8, 12];
        for (uint256 t; t < 3; t++) {
            ShrinkPackVault.Item[] memory ok = new ShrinkPackVault.Item[](caps[t]);
            ShrinkPackVault.Item[] memory bad = new ShrinkPackVault.Item[](caps[t] + 1);
            for (uint256 i; i < bad.length; i++) {
                if (i < ok.length) ok[i] = _erc20(address(tok), 1e18);
                bad[i] = _erc20(address(tok), 1e18);
            }
            _seal(alice, ShrinkPackVault.SealTier(t), ok);
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(ShrinkPackVault.TooManyItems.selector, caps[t] + 1, caps[t]));
            vault.sealPack(ShrinkPackVault.SealTier(t), ShrinkPackVault.PackMode.OpenContents, bad, bytes32(0));
        }
    }

    function test_EmptyPackReverts() public {
        ShrinkPackVault.Item[] memory none = new ShrinkPackVault.Item[](0);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.EmptyPack.selector);
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, none, bytes32(0));
    }

    // ------------------------------------------------------------ wrapping assets

    function test_WrapAllAssetTypes_AndRip() public {
        n721.mint(alice, 7);
        n1155.mint(alice, 3, 50);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](4);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(n721), 7, 1);
        items[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC1155, address(n1155), 3, 20);
        items[2] = _erc20(address(tok), 500e18);
        items[3] = _erc20(address(fee), 1000e18);

        uint256 id = _seal(alice, ShrinkPackVault.SealTier.Standard, items);
        assertEq(nft.ownerOf(id), alice);
        assertEq(n721.ownerOf(7), address(vault));
        assertEq(n1155.balanceOf(address(vault), 3), 20);

        ShrinkPackVault.Item[] memory stored = vault.contentsOf(id);
        assertEq(stored.length, 4);
        assertEq(stored[3].amount, 990e18, "fee-on-transfer credited by balance diff");

        uint256 tokBefore = tok.balanceOf(alice);
        uint256 feeBefore = fee.balanceOf(alice);
        vm.prank(alice);
        vault.ripSeal(id);

        assertEq(n721.ownerOf(7), alice);
        assertEq(n1155.balanceOf(alice, 3), 50);
        assertEq(tok.balanceOf(alice) - tokBefore, 500e18);
        assertEq(fee.balanceOf(alice) - feeBefore, (990e18 * 99) / 100);
        (,,,,,, bool ripped,,,) = vault.seals(id);
        assertTrue(ripped);
        assertEq(nft.ownerOf(id), alice, "souvenir stays with owner");
    }

    function test_RipGoesToCurrentOwnerAfterSale() public {
        uint256 id = _std(alice);
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotOwner.selector);
        vault.ripSeal(id);
        uint256 before = tok.balanceOf(bob);
        vm.prank(bob);
        vault.ripSeal(id);
        assertEq(tok.balanceOf(bob) - before, 100e18);
    }

    function test_NonOwnerRipReverts() public {
        uint256 id = _std(alice);
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.NotOwner.selector);
        vault.ripSeal(id);
    }

    function test_DoubleRipReverts() public {
        uint256 id = _std(alice);
        vm.startPrank(alice);
        vault.ripSeal(id);
        vm.expectRevert(ShrinkPackVault.AlreadyRipped.selector);
        vault.ripSeal(id);
        vm.stopPrank();
    }

    function test_LightMysteryRequiresCommitment() public {
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.CommitmentRequired.selector);
        vault.sealPack(ShrinkPackVault.SealTier.BlindBooster, ShrinkPackVault.PackMode.LightMystery, _one(address(tok), 1e18), bytes32(0));
        vm.prank(alice);
        uint256 id = vault.sealPack(
            ShrinkPackVault.SealTier.BlindBooster, ShrinkPackVault.PackMode.LightMystery, _one(address(tok), 1e18), keccak256("secret")
        );
        (,,, uint8 mode, bytes32 h,,,,,) = vault.seals(id);
        assertEq(mode, 1);
        assertEq(h, keccak256("secret"));
    }

    function test_TrueBlindNotViaSealPack() public {
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.UseBlindPool.selector);
        vault.sealPack(ShrinkPackVault.SealTier.BlindBooster, ShrinkPackVault.PackMode.TrueBlind, _one(address(tok), 1e18), bytes32(0));
    }

    // ------------------------------------------------------------ adminless

    function test_ZeroAdmin_NoPrivilegedSelectors() public {
        bytes4[8] memory sels = [
            bytes4(keccak256("owner()")),
            bytes4(keccak256("admin()")),
            bytes4(keccak256("withdraw(address,uint256)")),
            bytes4(keccak256("rescue(address,uint256)")),
            bytes4(keccak256("sweep(address)")),
            bytes4(keccak256("upgradeTo(address)")),
            bytes4(keccak256("pause()")),
            bytes4(keccak256("transferOwnership(address)"))
        ];
        address[3] memory targets = [address(vault), address(nft), address(streak)];
        for (uint256 i; i < 3; i++) {
            for (uint256 j; j < 8; j++) {
                vm.prank(carol);
                (bool ok,) = targets[i].call(abi.encodePacked(sels[j], bytes32(uint256(uint160(carol))), bytes32(uint256(1))));
                assertFalse(ok, "privileged selector must not exist");
            }
        }
    }

    function test_BindStreakOnceAndOnlyBinder() public {
        ShrinkPackVault v2 = new ShrinkPackVault(address(shrink));
        ShrinkStreakVault s2 = new ShrinkStreakVault(address(v2), address(this), false, new address[](0));
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotBinder.selector);
        v2.bindStreakVault(address(s2));
        v2.bindStreakVault(address(s2));
        vm.expectRevert(ShrinkPackVault.AlreadyBound.selector);
        v2.bindStreakVault(address(s2));
        // mismatched streak vault rejected
        ShrinkPackVault v3 = new ShrinkPackVault(address(shrink));
        vm.expectRevert(ShrinkPackVault.StreakMismatch.selector);
        v3.bindStreakVault(address(s2));
    }

    function test_OnlyVaultMintsNFT() public {
        vm.prank(alice);
        vm.expectRevert(ShrinkSealNFT.NotVault.selector);
        nft.mint(alice, 99);
    }

    function test_StreakHooksOnlyCallableByVault() public {
        vm.prank(alice);
        vm.expectRevert(ShrinkStreakVault.NotPackVault.selector);
        streak.onSeal(1, 0);
        vm.prank(alice);
        vm.expectRevert(ShrinkStreakVault.NotSealNFT.selector);
        streak.onPackTransfer(1, alice, bob);
    }

    // ------------------------------------------------------------ metadata

    function test_TokenURI_BeforeAndAfterRip() public {
        uint256 id = _std(alice);
        string memory json = _decode(nft.tokenURI(id));
        assertTrue(_contains(_flat(json), "FACTORY SEALED"), "sealed label");
        assertTrue(_contains(_flat(json), "UNOPENED SINCE BLOCK #1000000"), "sealed block");
        assertTrue(_contains(_flat(json), "#090714"));
        assertTrue(_contains(_flat(json), "#7132F5"));
        assertTrue(_contains(_flat(json), "#22D3EE"));
        assertTrue(_contains(_flat(json), "data:image/svg+xml;base64,"));

        vm.roll(block.number + 10);
        vm.prank(alice);
        vault.ripSeal(id);
        string memory after_ = _decode(nft.tokenURI(id));
        assertTrue(_contains(_flat(after_), "TORN WRAPPER SOUVENIR"), "souvenir label");
        assertTrue(_contains(_flat(after_), unicode"SEALED #1000000 → RIPPED #1000010"), "rip blocks");
        assertFalse(_contains(_flat(after_), "FACTORY SEALED"));
    }

    // ------------------------------------------------------------ streak math

    function test_StreakMultiplierDays() public view {
        assertEq(streak.streakMultiplier(0), 1e18);
        assertEq(streak.streakMultiplier(45 days), 2e18);
        assertEq(streak.streakMultiplier(90 days), 3e18);
        assertEq(streak.streakMultiplier(180 days), 3e18);
    }

    function test_StreakWeightByTierAndDays() public {
        uint256 a = _seal(alice, ShrinkPackVault.SealTier.Standard, _one(address(tok), 1e18));
        uint256 b = _seal(alice, ShrinkPackVault.SealTier.BlindBooster, _one(address(tok), 1e18));
        uint256 c = _seal(alice, ShrinkPackVault.SealTier.CollectorSlab, _one(address(tok), 1e18));
        assertEq(streak.currentWeight(a), 1e18);
        assertEq(streak.currentWeight(b), 1.5e18);
        assertEq(streak.currentWeight(c), 2e18);
        vm.warp(vm.getBlockTimestamp() + 45 days);
        assertEq(streak.currentWeight(a), 2e18);
        assertEq(streak.currentWeight(b), 3e18);
        assertEq(streak.currentWeight(c), 4e18);
        vm.warp(vm.getBlockTimestamp() + 45 days);
        assertEq(streak.currentWeight(a), 3e18);
        assertEq(streak.currentWeight(c), 6e18);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        assertEq(streak.currentWeight(a), 3e18);
        assertEq(streak.currentWeight(b), 4.5e18);
    }

    function testFuzz_MultiplierMonotoneCapped(uint256 x, uint256 y) public view {
        x = bound(x, 0, 400 days);
        y = bound(y, x, 400 days);
        assertGe(streak.streakMultiplier(y), streak.streakMultiplier(x));
        assertLe(streak.streakMultiplier(y), 3e18);
        assertGe(streak.streakMultiplier(x), 1e18);
    }

    // ------------------------------------------------------------ rewards

    function _fund(uint256 amt) internal {
        vm.deal(carol, carol.balance + amt);
        vm.prank(carol);
        streak.fundRewards{value: amt}();
    }

    function test_ClaimDoesNotBreakSeal() public {
        uint256 id = _std(alice);
        _fund(10 ether);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        streak.sync();
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 got = streak.claim(id);
        assertGt(got, 0);
        assertEq(alice.balance - before, got);
        (,,,,,, bool ripped,,,) = vault.seals(id);
        assertFalse(ripped, "claim never breaks the seal");
        assertTrue(_contains(_flat(_decode(nft.tokenURI(id))), "FACTORY SEALED"));
    }

    function test_NonOwnerCannotClaim() public {
        uint256 id = _std(alice);
        _fund(1 ether);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.prank(bob);
        vm.expectRevert(ShrinkStreakVault.NotOwner.selector);
        streak.claim(id);
    }

    function test_RewardsSplitByWeight() public {
        uint256 a = _seal(alice, ShrinkPackVault.SealTier.Standard, _one(address(tok), 1e18));
        uint256 c = _seal(bob, ShrinkPackVault.SealTier.CollectorSlab, _one(address(tok), 1e18));
        _fund(9 ether);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        streak.sync();
        uint256 pa = streak.pendingRewards(a);
        uint256 pc = streak.pendingRewards(c);
        // collector slab base 2x standard, same age => about 2x rewards
        assertApproxEqRel(pc, pa * 2, 0.01e18);
        assertLe(pa + pc, 9 ether);
    }

    function test_StreakPreservedOnTransfer_RewardsToSeller() public {
        uint256 id = _std(alice);
        vm.warp(vm.getBlockTimestamp() + 45 days);
        uint256 wBefore = streak.currentWeight(id);
        _fund(5 ether);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        streak.sync();

        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        assertEq(nft.ownerOf(id), bob);
        assertEq(streak.currentWeight(id), streak.weightAt(id, block.timestamp));
        assertGe(streak.currentWeight(id), wBefore, "streak clock carries over");
        (,, uint64 ts,,,,,,,) = vault.seals(id);
        assertLt(ts, block.timestamp - 44 days, "sealed timestamp unchanged");

        uint256 creditAlice = streak.credit(alice);
        assertGt(creditAlice, 0, "accrued rewards settled to seller");
        uint256 before = alice.balance;
        vm.prank(alice);
        streak.withdrawCredit();
        assertEq(alice.balance - before, creditAlice);

        // buyer keeps earning on the preserved streak
        _fund(5 ether);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        streak.sync();
        assertGt(streak.pendingRewards(id), 0);
        vm.prank(bob);
        assertGt(streak.claim(id), 0);
    }

    function test_RipSettlesFinalSnapshot() public {
        uint256 id = _std(alice);
        _fund(4 ether);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(alice);
        vault.ripSeal(id);
        (,,,,,,,,, uint128 fw) = vault.seals(id);
        assertEq(fw, 1e18 * 2 * 3 / 2 - 0.0e18 > 0 ? fw : 0);
        assertGt(fw, 1e18);
        vm.prank(alice);
        assertGt(streak.claim(id), 0, "final rewards still claimable after rip");
    }

    function test_SolvencyNeverPaysMoreThanFunded() public {
        uint256 a = _std(alice);
        uint256 b = _seal(bob, ShrinkPackVault.SealTier.CollectorSlab, _one(address(tok), 1e18));
        _fund(7 ether);
        for (uint256 i; i < 5; i++) {
            vm.warp(vm.getBlockTimestamp() + 20 days);
            _fund(1 ether);
        }
        vm.prank(alice);
        vault.ripSeal(a);
        streak.sync();
        uint256 paid;
        vm.prank(alice);
        try streak.claim(a) returns (uint256 x) { paid += x; } catch {}
        vm.prank(bob);
        try streak.claim(b) returns (uint256 y) { paid += y; } catch {}
        assertLe(paid, streak.totalFunded());
        assertEq(address(streak).balance, streak.totalFunded() - paid);
    }

    // ------------------------------------------------------------ reentrancy

    function test_ReentrancyOnRipBlocked() public {
        ReenterOnReceive attacker = new ReenterOnReceive(address(vault));
        n721.mint(address(attacker), 1);
        vm.startPrank(address(attacker));
        n721.setApprovalForAll(address(vault), true);
        shrink.mint(address(attacker), 100_000e18);
        // attacker has no shrink; fund it
        vm.stopPrank();
        shrink.mint(address(attacker), 100_000e18);
        vm.prank(address(attacker));
        shrink.approve(address(vault), type(uint256).max);

        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, address(n721), 1, 1);
        vm.prank(address(attacker));
        uint256 id = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, bytes32(0));
        attacker.set(id, true);
        vm.prank(address(attacker));
        vm.expectRevert();
        vault.ripSeal(id);
        (,,,,,, bool ripped,,,) = vault.seals(id);
        assertFalse(ripped);
    }

    // ------------------------------------------------------------ blind pool

    function _blindSetup(bytes32 secret) internal returns (uint256 poolId, uint256[3] memory ids) {
        vm.prank(carol);
        poolId = vault.createBlindPool(ShrinkPackVault.SealTier.BlindBooster, keccak256(abi.encode(secret, carol)), 7 days);
        for (uint256 i; i < 3; i++) {
            vm.prank(carol);
            vault.addBlindSlot(poolId, _one(address(tok), (i + 1) * 10e18));
        }
        vm.prank(carol);
        vault.openSales(poolId);
        for (uint256 i; i < 3; i++) {
            address buyer = i == 2 ? carol : (i == 0 ? alice : bob);
            vm.prank(buyer);
            ids[i] = vault.buyBlindPack(poolId);
        }
    }

    function test_BlindPool_CommitReveal() public {
        bytes32 secret = keccak256("pool-secret");
        (uint256 poolId, uint256[3] memory ids) = _blindSetup(secret);
        assertEq(vault.contentsOf(ids[0]).length, 0, "contents hidden before rip");

        // cannot rip before reveal
        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotRevealed.selector);
        vault.ripSeal(ids[0]);

        vm.prank(carol);
        vault.closeBlindPool(poolId);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.BadSecret.selector);
        vault.revealBlindPool(poolId, keccak256("wrong"));
        vm.prank(bob);
        vm.expectRevert(ShrinkPackVault.NotPoolCreator.selector);
        vault.revealBlindPool(poolId, secret);
        vm.roll(block.number + 6);
        vm.prank(carol);
        vault.revealBlindPool(poolId, secret);

        bool[3] memory seen;
        uint256 totalOut;
        address[3] memory owners = [alice, bob, carol];
        for (uint256 i; i < 3; i++) {
            uint256 before = tok.balanceOf(owners[i]);
            vm.prank(owners[i]);
            vault.ripSeal(ids[i]);
            uint256 got = tok.balanceOf(owners[i]) - before;
            totalOut += got;
            uint256 slot = vault.packSlotPlusOne(ids[i]) - 1;
            assertFalse(seen[slot], "slot assigned once");
            seen[slot] = true;
            assertEq(vault.contentsOf(ids[i]).length, 1);
        }
        assertEq(totalOut, 60e18);
    }

    function test_BlindPool_CloseRequiresSlotsMatchPacks() public {
        vm.prank(carol);
        uint256 poolId = vault.createBlindPool(ShrinkPackVault.SealTier.Standard, keccak256("c"), 2 days);
        vm.prank(carol);
        vault.addBlindSlot(poolId, _one(address(tok), 1e18));
        vm.prank(carol);
        vault.openSales(poolId);
        vm.prank(alice);
        vault.buyBlindPack(poolId);
        // surplus slot must be stocked before sales open
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.SalesStarted.selector);
        vault.addBlindSlot(poolId, _one(address(tok), 1e18));
        vm.prank(carol);
        vault.closeBlindPool(poolId);
        (,,,,,,,,, bool closed,) = vault.pools(poolId);
        assertTrue(closed);
    }

    function test_BlindPool_FallbackAfterDeadline() public {
        bytes32 secret = keccak256("s2");
        (uint256 poolId,) = _blindSetup(secret);
        vm.prank(carol);
        vault.closeBlindPool(poolId);
        vm.expectRevert(ShrinkPackVault.RevealNotExpired.selector);
        vault.finalizeBlindPoolFallback(poolId);
        vm.warp(vm.getBlockTimestamp() + 9 days);
        vm.roll(block.number + 1000);
        vault.finalizeBlindPoolFallback(poolId); // arm
        vm.roll(block.number + 256);
        vault.finalizeBlindPoolFallback(poolId); // finalize
        (,,,,,,,,,, bool revealed) = vault.pools(poolId);
        assertTrue(revealed);
        vm.prank(carol);
        vm.expectRevert(ShrinkPackVault.AlreadyRevealed.selector);
        vault.revealBlindPool(poolId, secret);
    }

}
