// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";
import {ShrinkFeeRouter} from "../src/ShrinkFeeRouter.sol";

/// @title DeployShrinkWrapped
/// @notice DRY-RUN ONLY deployment planner for the Shrink Wrapped pack contracts on Ink L2 (57073).
///         Reads SHRINK_TOKEN (the live $SHRINK address once launched on Hookit Factory v3) and optionally
///         ALLOWLIST_CURATOR (defaults to the broadcasting sender). The curator can ONLY edit the streak
///         eligibility allowlist; it has no custody power.
///         Run WITHOUT --broadcast:
///           SHRINK_TOKEN=0x... forge script script/DeployShrinkWrapped.s.sol --rpc-url https://rpc-gel.inkonchain.com
///         Nothing is signed or sent unless someone explicitly adds --broadcast, which requires Chris's approval.
contract DeployShrinkWrapped is Script {
    // Verified Ink collections (initial streak-eligibility allowlist)
    address constant HARDWIRED_QUOTRONS = 0x69b56842c64bBEAa58A7B7659761059E34147Be1;
    address constant TEMPLARS_OF_THE_STORM = 0x46625E7de9894D83fca49E79cB53B5C25550cE99;
    address constant PRTSCN = 0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448;
    // QUOTRONS Rewards Converter (Terminal Pot). On an Ink fork it accepts plain ETH and WETH transfers.
    address constant QUOTRONS_REWARDS_CONVERTER = 0x5Fb504eE305e3d124FA8d7FC5DbfA670F34fe66B;
    uint16 constant STREAK_BPS = 7500; // 75% to ShrinkStreakVault, 25% to the QUOTRONS Terminal Pot

    function run() external {
        address shrink = vm.envAddress("SHRINK_TOKEN");
        address curator = vm.envOr("ALLOWLIST_CURATOR", msg.sender);
        require(shrink.code.length > 0, "SHRINK_TOKEN has no code on this chain");
        require(block.chainid == 57073, "not Ink (57073)");

        address[] memory eligible = new address[](3);
        eligible[0] = HARDWIRED_QUOTRONS;
        eligible[1] = TEMPLARS_OF_THE_STORM;
        eligible[2] = PRTSCN;

        vm.startBroadcast();
        ShrinkPackVault vault = new ShrinkPackVault(shrink);
        // requireEligibleAsset = true on mainnet: stops spam-NFT sybil farming of ETH streak rewards.
        ShrinkStreakVault streak = new ShrinkStreakVault(address(vault), curator, true, eligible);
        vault.bindStreakVault(address(streak));
        ShrinkFeeRouter router =
            new ShrinkFeeRouter(payable(address(streak)), payable(QUOTRONS_REWARDS_CONVERTER), STREAK_BPS);
        vm.stopBroadcast();

        console.log("ShrinkPackVault:  ", address(vault));
        console.log("ShrinkSealNFT:    ", address(vault.nft()));
        console.log("ShrinkStreakVault:", address(streak));
        console.log("ShrinkFeeRouter:  ", address(router));
        console.log("Allowlist curator:", curator);
        console.log("DRY RUN unless --broadcast was passed.");
    }
}
