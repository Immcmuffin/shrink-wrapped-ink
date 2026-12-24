// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

contract MockERC20 {
    string public name = "Mock";
    string public symbol = "MOCK";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
        totalSupply += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) public virtual returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) public virtual returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// @dev 1% fee on every transfer, burned.
contract MockFeeERC20 is MockERC20 {
    function transfer(address to, uint256 a) public override returns (bool) {
        uint256 fee = a / 100;
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a - fee;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) public override returns (bool) {
        allowance[f][msg.sender] -= a;
        uint256 fee = a / 100;
        balanceOf[f] -= a;
        balanceOf[t] += a - fee;
        return true;
    }
}

contract MockERC721 {
    mapping(uint256 => address) public ownerOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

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
    }
}

contract MockERC1155 {
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id, uint256 a) external {
        balanceOf[to][id] += a;
    }

    function setApprovalForAll(address op, bool ok) external {
        isApprovedForAll[msg.sender][op] = ok;
    }

    function safeTransferFrom(address from, address to, uint256 id, uint256 a, bytes calldata data) external {
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "auth");
        balanceOf[from][id] -= a;
        balanceOf[to][id] += a;
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) =
                to.call(abi.encodeWithSelector(0xf23a6e61, msg.sender, from, id, a, data));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == 0xf23a6e61, "receiver");
        }
    }
}

/// @dev ERC-721 receiver that re-enters the vault on rip payout.
contract ReenterOnReceive {
    address public vault;
    uint256 public tokenId;
    bool public attack;

    constructor(address v) {
        vault = v;
    }

    function set(uint256 id, bool a) external {
        tokenId = id;
        attack = a;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4) {
        if (attack) {
            (bool ok, bytes memory ret) = vault.call(abi.encodeWithSignature("ripSeal(uint256)", tokenId));
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        return 0x150b7a02;
    }
}
