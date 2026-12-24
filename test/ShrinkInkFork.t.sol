// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkSealNFT} from "../src/ShrinkSealNFT.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {ShrinkFeeRouter} from "../src/ShrinkFeeRouter.sol";
import {MockERC20} from "./mocks/Mocks.sol";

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
