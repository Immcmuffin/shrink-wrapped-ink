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

/// @dev Hardwired QUOTRONS stand-in: ERC-721 plus hardwiredOwnerOf. `notHardwired` ids report address(0).
contract MockHardwiredQUOTRON {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    mapping(uint256 => bool) public notHardwired;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function setNotHardwired(uint256 id, bool v) external {
        notHardwired[id] = v;
    }

    function hardwiredOwnerOf(uint256 id) external view returns (address) {
        if (notHardwired[id] || ownerOf[id] == address(0)) return address(0);
        return ownerOf[id];
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        ownerOf[id] = to;
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, id, bytes("")));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0x150b7a02, "receiver");
        }
    }
}

/// @dev ERC-721 that authorises by caller and does not check `from` against the owner.
contract LooseFromERC721 {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function supportsInterface(bytes4 i) external pure returns (bool) {
        return i == 0x01ffc9a7 || i == 0x80ac58cd;
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        require(msg.sender == ownerOf[id] || isApprovedForAll[ownerOf[id]][msg.sender], "auth");
        ownerOf[id] = to;
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, id, bytes("")));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0x150b7a02, "receiver");
        }
    }
}

/// @dev Hardwired QUOTRON stand-in whose hardwiredOwnerOf can be switched to burn all forwarded gas.
contract BurningHardwiredQUOTRON {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    bool public burn;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function setBurn(bool v) external {
        burn = v;
    }

    function hardwiredOwnerOf(uint256 id) external view returns (address) {
        if (burn) {
            while (true) {}
        }
        return ownerOf[id];
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function supportsInterface(bytes4 i) external pure returns (bool) {
        return i == 0x01ffc9a7 || i == 0x80ac58cd;
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        ownerOf[id] = to;
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, id, bytes("")));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0x150b7a02, "receiver");
        }
    }
}

/// @dev Contract curator that can call the vault and approve pulls, but cannot receive ERC-721s.
contract NonReceiverCurator {
    ShrinkPackVault public vault;

    constructor(ShrinkPackVault v) {
        vault = v;
    }

    function open(bytes32 commitment) external returns (uint256) {
        return vault.createBlindPool(ShrinkPackVault.SealTier.Standard, commitment, 1 days);
    }

    function add(uint256 poolId, ShrinkPackVault.Item[] calldata items) external {
        vault.addBlindSlot(poolId, items);
    }

    function openSales(uint256 poolId) external {
        vault.openSales(poolId);
    }

    function close(uint256 poolId) external {
        vault.closeBlindPool(poolId);
    }

    function reveal(uint256 poolId, bytes32 secret) external {
        vault.revealBlindPool(poolId, secret);
    }

    function recoverFull(uint256 poolId, uint256 position, uint256 index, address to) external {
        vault.recoverSurplusItemFullGas(poolId, position, index, to);
    }
}

/// @dev ERC-20 whose transfer() burns ~560k gas via fresh storage writes (stand-in for a heavy ERC-404 move).
contract HeavyTransferERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(uint256 => uint256) private junk;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        for (uint256 i; i < 25; i++) {
            junk[uint256(keccak256(abi.encode(to, a, i, block.number, gasleft())))] = i + 1;
        }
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

/// @dev Honest ERC-20 whose transfer() costs ~320k gas (13 fresh writes). Used for 63/64 starvation tests.
contract CostlyTransferERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(uint256 => uint256) private junk;
    bool public paused;

    function setPaused(bool p) external {
        paused = p;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        require(!paused, "paused");
        for (uint256 i; i < 13; i++) {
            junk[uint256(keccak256(abi.encode(msg.sender, to, a, i, uint256(1))))] = i + 1;
        }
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

/// @dev ERC-721 with ownerOf/transferFrom/balanceOf but no ERC-165.
contract LegacyERC721No165 {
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

    function transferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        ownerOf[id] = to;
        balanceOf[from] -= 1;
        balanceOf[to] += 1;
    }
}

/// @dev ERC-721 whose safeTransferFrom also pushes a companion NFT into `vault` after the receiver hook.
contract CompanionPushERC721 {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    address public companion;
    address public vault;
    uint256 public companionId;

    function configure(address c, address v, uint256 id) external {
        companion = c;
        vault = v;
        companionId = id;
    }

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        ownerOf[id] = to;
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, id, bytes("")));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0x150b7a02, "receiver");
        }
        if (companion != address(0) && vault != address(0) && to == vault) {
            // Push companion with operator == from == this contract (direct-push rules).
            MockERC721Like(companion).safeTransferFrom(address(this), vault, companionId);
        }
    }
}

interface MockERC721Like {
    function safeTransferFrom(address from, address to, uint256 id) external;
}

/// @dev ERC-20 that invokes `onTransferCallback()` on `from` during `transferFrom` (ERC-777-style sender hook).
contract CallbackERC20 is MockERC20 {
    function transferFrom(address from, address to, uint256 a) public override returns (bool) {
        bool ok = super.transferFrom(from, to, a);
        CloseOnCallback(from).onTransferCallback();
        return ok;
    }
}
