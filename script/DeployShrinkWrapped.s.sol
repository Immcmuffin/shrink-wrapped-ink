// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShrinkPackVault} from "../src/ShrinkPackVault.sol";
import {ShrinkStreakVault} from "../src/ShrinkStreakVault.sol";

/// @title DeployShrinkWrapped
/// @notice DRY-RUN ONLY deployment planner for the Shrink Wrapped pack contracts on Ink L2 (57073).
///         Reads SHRINK_TOKEN (the live $SHRINK address once launched on Hookit Factory v3).
///         Run WITHOUT --broadcast:
///           SHRINK_TOKEN=0x... forge script script/DeployShrinkWrapped.s.sol --rpc-url https://rpc-gel.inkonchain.com
///         Nothing is signed or sent unless someone explicitly adds --broadcast, which requires Chris's approval.
contract DeployShrinkWrapped is Script {
    function run() external {
        address shrink = vm.envAddress("SHRINK_TOKEN");
        require(shrink.code.length > 0, "SHRINK_TOKEN has no code on this chain");
        require(block.chainid == 57073, "not Ink (57073)");

        vm.startBroadcast();
        ShrinkPackVault vault = new ShrinkPackVault(shrink);
        ShrinkStreakVault streak = new ShrinkStreakVault(address(vault));
        vault.bindStreakVault(address(streak));
        vm.stopBroadcast();

        console.log("ShrinkPackVault:  ", address(vault));
        console.log("ShrinkSealNFT:    ", address(vault.nft()));
        console.log("ShrinkStreakVault:", address(streak));
        console.log("DRY RUN unless --broadcast was passed.");
    }
}
