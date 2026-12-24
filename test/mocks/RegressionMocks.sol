// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "./Mocks.sol";
import {ShrinkPackVault} from "../../src/ShrinkPackVault.sol";

// ---- regression mocks (audit fixes) ----

/// @dev Contract with only a permissive fallback (WETH9-style): accepts any call, moves nothing.
contract PhantomToken {
    fallback() external payable {}
    receive() external payable {}
}

/// @dev ERC-721 that also reports supportsInterface(0x80ac58cd) and shares the transferFrom selector.
contract ERC721AsERC20 {
    mapping(uint256 => address) public ownerOf;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
        balanceOf[to] += 1;
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x80ac58cd || id == 0x01ffc9a7;
    }

    function transferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        ownerOf[id] = to;
        balanceOf[from] -= 1;
        balanceOf[to] += 1;
    }
}

/// @dev ERC-20 whose transfers out of the vault can be switched off (paused / poisoned token).
contract SwitchERC20 is MockERC20 {
    bool public blocked;
    bool public burnGas;

    function setBlocked(bool b) external {
        blocked = b;
    }

    function setBurnGas(bool b) external {
        burnGas = b;
    }

    function transfer(address to, uint256 a) public override returns (bool) {
        if (burnGas) {
            while (true) {}
        }
        require(!blocked, "blocked");
        return super.transfer(to, a);
    }
}

/// @dev Helper contract that tries to close a pool from inside a token callback during addBlindSlot.
contract CloseOnCallback {
    ShrinkPackVault public vault;
    uint256 public poolId;
    bool public tried;
    bool public closedOk;

    constructor(ShrinkPackVault v) {
        vault = v;
    }

    function setPool(uint256 p) external {
        poolId = p;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4) {
        _tryClose();
        return 0xf23a6e61;
    }

    function onTransferCallback() external {
        _tryClose();
    }

    function _tryClose() internal {
        if (!tried) {
            tried = true;
            try vault.closeBlindPool(poolId) {
                closedOk = true;
            } catch {}
        }
    }
}

/// @dev ERC-20 that invokes `onTransferCallback()` on `from` during `transferFrom` (ERC-777-style sender hook).
contract CallbackERC20 is MockERC20 {
    function transferFrom(address from, address to, uint256 a) public override returns (bool) {
        bool ok = super.transferFrom(from, to, a);
        CloseOnCallback(from).onTransferCallback();
        return ok;
    }
}
