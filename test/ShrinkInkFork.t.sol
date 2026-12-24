// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {ShrinkFeeRouter} from "../src/ShrinkFeeRouter.sol";
import {MockERC20, MockERC721} from "./mocks/Mocks.sol";

interface IQuotronsConverter {
    function unassignedWeth() external view returns (uint256);
}

interface IERC20View {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// @notice Ink L2 fork checks. Run: forge test --match-path test/ShrinkInkFork.t.sol
///         Skipped automatically when the Ink RPC is unreachable.
contract ShrinkInkForkTest is Test {
    address constant FACTORY_V3 = 0x8098eD381d8145682618Eb2de779dB0d06d4050a;
    address constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    bool forked;
    MockERC20 shrink;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;
    address alice = address(0xA11CE);

    function setUp() public {
        try vm.createSelectFork("https://rpc-gel.inkonchain.com") returns (uint256) {
            forked = true;
        } catch {
            forked = false;
        }
        if (!forked) return;
        // Stand-in for $SHRINK until the token is live on Factory v3.
        shrink = new MockERC20();
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        streak = new ShrinkStreakVault(address(vault), address(this), false, new address[](0));
        vault.bindStreakVault(address(streak));
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
        }
        _;
    }

    function test_Fork_ChainIdIsInk() public onlyFork {
        assertEq(block.chainid, 57073);
    }

    function test_Fork_FactoryV3HasCode() public onlyFork {
        assertGt(FACTORY_V3.code.length, 0);
    }

    function test_Fork_USDGMetadata() public onlyFork {
        assertGt(USDG.code.length, 0);
        assertEq(IERC20View(USDG).symbol(), "USDG");
        assertEq(IERC20View(USDG).decimals(), 6);
    }

    function test_Fork_WrapLiveUSDG_AndRip() public onlyFork {
        deal(USDG, alice, 1_000e6);
        shrink.mint(alice, 100_000e18);
        vm.startPrank(alice);
        shrink.approve(address(vault), type(uint256).max);
        IERC20View(USDG).approve(address(vault), type(uint256).max);

        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, USDG, 0, 250e6);
        uint256 id = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
        vm.stopPrank();

        assertEq(nft.ownerOf(id), alice);
        assertEq(IERC20View(USDG).balanceOf(address(vault)), 250e6);
        assertEq(shrink.balanceOf(DEAD), 10_000e18);

        vm.prank(alice);
        vault.ripSeal(id);
        assertEq(IERC20View(USDG).balanceOf(alice), 1_000e6);
        assertEq(IERC20View(USDG).balanceOf(address(vault)), 0);
    }

    function test_Fork_ShrinkStandInBurnTiers() public onlyFork {
        shrink.mint(alice, 1_000_000e18);
        vm.startPrank(alice);
        shrink.approve(address(vault), type(uint256).max);
        deal(USDG, alice, 10e6);
        IERC20View(USDG).approve(address(vault), type(uint256).max);
        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](1);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC20, USDG, 0, 1e6);
        vault.sealPack(ShrinkPackVault.SealTier.BlindBooster, ShrinkPackVault.PackMode.LightMystery, items, keccak256("c"));
        vault.sealPack(ShrinkPackVault.SealTier.CollectorSlab, ShrinkPackVault.PackMode.OpenContents, items, 0);
        vm.stopPrank();
        assertEq(shrink.balanceOf(DEAD), 75_000e18);
    }

    function test_Fork_FeeRouterSplits75_25ToQuotronsConverter() public onlyFork {
        address payable converter = payable(0x5Fb504eE305e3d124FA8d7FC5DbfA670F34fe66B);
        assertGt(converter.code.length, 0, "QUOTRONS Rewards Converter has code on Ink");

        ShrinkFeeRouter router = new ShrinkFeeRouter(payable(address(streak)), converter, 7500);
        uint256 beforeUnassigned = IQuotronsConverter(converter).unassignedWeth();

        vm.deal(address(this), 4 ether);
        (bool sent,) = address(router).call{value: 4 ether}("");
        assertTrue(sent, "router accepts plain ETH");

        (uint256 toStreak, uint256 toQuotrons) = router.distribute();
        assertEq(toStreak, 3 ether, "75% to ShrinkStreakVault");
        assertEq(toQuotrons, 1 ether, "25% to QUOTRONS Rewards Converter");
        assertEq(streak.totalFunded(), 3 ether, "streak vault funded");
        assertEq(address(router).balance, 0, "router drained");

        uint256 afterUnassigned = IQuotronsConverter(converter).unassignedWeth();
        assertEq(afterUnassigned - beforeUnassigned, 1 ether, "converter unassignedWeth increased 1:1");
    }
}

// ------------------------------------------------------------ Hardwired QUOTRONS direct-push sealing
interface IQuotronTerminals {
    function ownerOf(uint256 id) external view returns (address);
    function hardwiredOwnerOf(uint256 id) external view returns (address);
    function getTransferValidator() external view returns (address);
    function approve(address to, uint256 id) external;
    function setApprovalForAll(address op, bool ok) external;
    function transferFrom(address from, address to, uint256 id) external;
    function safeTransferFrom(address from, address to, uint256 id) external;
}

interface ITransferValidator {
    function getCollectionSecurityPolicy(address collection) external view returns (uint8, uint120, uint120);
}

/// @notice Live Ink L2 fork checks for direct-push sealing of a real Hardwired QUOTRON (ERC721-C, validator level 3).
contract ShrinkQuotronPushForkTest is Test {
    address constant TERMINALS = 0x69b56842c64bBEAa58A7B7659761059E34147Be1;
    address constant VALIDATOR = 0xA000027A9B2802E1ddf7000061001e5c005A0000;
    address constant TEMPLARS = 0x46625E7de9894D83fca49E79cB53B5C25550cE99;
    /// @dev Real hardwired terminal #1, held by an EOA at the fork block (verified with ownerOf / hardwiredOwnerOf).
    uint256 constant QUOTRON_ID = 1;

    bool forked;
    MockERC20 shrink;
    ShrinkPackVault vault;
    ShrinkSealNFT nft;
    ShrinkStreakVault streak;
    IQuotronTerminals terminals = IQuotronTerminals(TERMINALS);
    address holder;
    address alice = address(0xA11CE);

    function setUp() public {
        try vm.createSelectFork("https://rpc-gel.inkonchain.com") returns (uint256) {
            forked = true;
        } catch {
            forked = false;
        }
        if (!forked) return;
        shrink = new MockERC20();
        vault = new ShrinkPackVault(address(shrink));
        nft = vault.nft();
        address[] memory list = new address[](3);
        list[0] = TERMINALS;
        list[1] = TEMPLARS;
        list[2] = 0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448;
        streak = new ShrinkStreakVault(address(vault), address(this), true, list);
        vault.bindStreakVault(address(streak));

        holder = terminals.ownerOf(QUOTRON_ID);
        shrink.mint(holder, 1_000_000e18);
        shrink.mint(alice, 1_000_000e18);
        vm.prank(holder);
        shrink.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        shrink.approve(address(vault), type(uint256).max);
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
        }
        _;
    }

    function _q() internal pure returns (ShrinkPackVault.Item[] memory a) {
        a = new ShrinkPackVault.Item[](1);
        a[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, TERMINALS, QUOTRON_ID, 1);
    }

    function test_Fork_Quotron_RealHardwiredHolderIsEOA_ValidatorLevel3() public onlyFork {
        assertEq(block.chainid, 57073);
        assertEq(terminals.getTransferValidator(), VALIDATOR, "Limit Break validator");
        (uint8 level,,) = ITransferValidator(VALIDATOR).getCollectionSecurityPolicy(TERMINALS);
        assertEq(level, 3, "security level 3");
        assertEq(terminals.hardwiredOwnerOf(QUOTRON_ID), holder, "terminal is hardwired");
        assertGt(uint160(holder), 0);
        assertEq(holder.code.length, 0, "holder is an EOA");
        emit log_named_address("Hardwired QUOTRON holder", holder);
        emit log_named_uint("fork block", block.number);
    }

    function test_Fork_Quotron_ApproveAndSealPackRevertsAtValidator() public onlyFork {
        vm.startPrank(holder);
        terminals.approve(address(vault), QUOTRON_ID);
        terminals.setApprovalForAll(address(vault), true);
        vm.expectRevert();
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _q(), 0);
        vm.stopPrank();
        assertEq(terminals.ownerOf(QUOTRON_ID), holder, "QUOTRON never left the holder");
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), address(0));
        assertEq(shrink.balanceOf(holder), 1_000_000e18, "no $SHRINK burned on revert");
    }

    function test_Fork_Quotron_DirectPushSealAndRip() public onlyFork {
        vm.prank(holder);
        terminals.safeTransferFrom(holder, address(vault), QUOTRON_ID);
        assertEq(terminals.ownerOf(QUOTRON_ID), address(vault), "direct push accepted by validator");
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), holder);

        vm.prank(holder);
        uint256 id =
            vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _q(), 0);
        assertEq(nft.ownerOf(id), holder);
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), address(0));
        assertEq(terminals.ownerOf(QUOTRON_ID), address(vault));
        assertTrue(streak.eligibleCollection(TERMINALS));
        assertEq(vault.streakProfileBps(id), 10_000, "real Hardwired QUOTRON recognized as allowlisted");

        vm.prank(holder);
        vault.ripSeal(id);
        assertEq(terminals.ownerOf(QUOTRON_ID), holder, "rip returns the real QUOTRON");
        assertEq(terminals.hardwiredOwnerOf(QUOTRON_ID), holder);
    }

    function test_Fork_Quotron_DirectPushSealWithPartnerBoostAndPartialRip() public onlyFork {
        // Hardwired QUOTRON (pushed) + plain pulled ERC-721 etched at Templars address -> 1.25x
        vm.etch(TEMPLARS, address(new MockERC721()).code);
        MockERC721(TEMPLARS).mint(holder, 5);
        vm.prank(holder);
        MockERC721(TEMPLARS).setApprovalForAll(address(vault), true);

        vm.prank(holder);
        terminals.safeTransferFrom(holder, address(vault), QUOTRON_ID);

        ShrinkPackVault.Item[] memory items = new ShrinkPackVault.Item[](2);
        items[0] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, TEMPLARS, 5, 1);
        items[1] = ShrinkPackVault.Item(ShrinkPackVault.AssetKind.ERC721, TERMINALS, QUOTRON_ID, 1);
        vm.prank(holder);
        uint256 id = vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, items, 0);
        assertEq(vault.streakProfileBps(id), 12_500, "QUOTRON + Templar combo boost");

        vm.prank(holder);
        vault.ripSealPartial(id);
        assertEq(vault.pendingItemCount(id), 0);
        assertEq(terminals.ownerOf(QUOTRON_ID), holder);
        assertEq(MockERC721(TEMPLARS).ownerOf(5), holder);
    }

    function test_Fork_Quotron_WithdrawStagedReturnsToHolder() public onlyFork {
        vm.prank(holder);
        terminals.safeTransferFrom(holder, address(vault), QUOTRON_ID);
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), holder);

        vm.prank(alice);
        vm.expectRevert(ShrinkPackVault.NotStagedOwner.selector);
        vault.withdrawStagedERC721(TERMINALS, QUOTRON_ID);

        vm.prank(holder);
        vault.withdrawStagedERC721(TERMINALS, QUOTRON_ID);
        assertEq(terminals.ownerOf(QUOTRON_ID), holder, "staged QUOTRON returned");
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), address(0));
    }

    function test_Fork_Quotron_OtherUserCannotSealOrOperatorPush() public onlyFork {
        // approved operator push is refused by the validator (level 3)
        vm.prank(holder);
        terminals.setApprovalForAll(alice, true);
        vm.prank(alice);
        vm.expectRevert();
        terminals.safeTransferFrom(holder, address(vault), QUOTRON_ID);

        vm.prank(holder);
        terminals.safeTransferFrom(holder, address(vault), QUOTRON_ID);
        vm.prank(alice);
        vm.expectRevert();
        vault.sealPack(ShrinkPackVault.SealTier.Standard, ShrinkPackVault.PackMode.OpenContents, _q(), 0);
        assertEq(vault.stagedERC721Owner(TERMINALS, QUOTRON_ID), holder);
        assertEq(terminals.ownerOf(QUOTRON_ID), address(vault));
    }
}
