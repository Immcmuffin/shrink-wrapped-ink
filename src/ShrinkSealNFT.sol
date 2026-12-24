// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShrinkPackVault} from "./ShrinkPackVault.sol";

interface IStreakTransferHook {
    function onPackTransfer(uint256 tokenId, address from, address to) external;
}

/// @title ShrinkSealNFT
/// @notice ERC-721 "Shrink Pack" token for Shrink Wrapped ($SHRINK) on Ink L2 (57073).
///         Minted, sealed and ripped only by the immutable ShrinkPackVault. Fully on-chain SVG + JSON tokenURI.
///         Adminless: no owner, no privileged role other than the vault itself.
/// @dev Seal state lives in the vault (single source of truth); this contract renders it.
contract ShrinkSealNFT {
    string public constant name = "Shrink Wrapped Pack";
    string public constant symbol = "SHRINKPACK";

    address public immutable vault;

    mapping(uint256 => address) private _ownerOf;
    mapping(address => uint256) private _balanceOf;
    mapping(uint256 => address) private _tokenApprovals;
    mapping(address => mapping(address => bool)) private _operatorApprovals;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event MetadataUpdate(uint256 _tokenId);
    event TornWrapper(uint256 indexed tokenId);

    error NotVault();
    error NotAuthorized();
    error NotMinted();
    error WrongFrom();
    error ZeroAddress();
    error UnsafeRecipient();
    error ProtocolRecipient();

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault();
        _;
    }

    constructor(address vault_) {
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    // ---------------------------------------------------------------- ERC-721

    function balanceOf(address owner) public view returns (uint256) {
        if (owner == address(0)) revert ZeroAddress();
        return _balanceOf[owner];
    }

    function ownerOf(uint256 tokenId) public view returns (address owner) {
        owner = _ownerOf[tokenId];
        if (owner == address(0)) revert NotMinted();
    }

    function getApproved(uint256 tokenId) public view returns (address) {
        if (_ownerOf[tokenId] == address(0)) revert NotMinted();
        return _tokenApprovals[tokenId];
    }

    function isApprovedForAll(address owner, address operator) public view returns (bool) {
        return _operatorApprovals[owner][operator];
    }

    function approve(address spender, uint256 tokenId) external {
        address owner = ownerOf(tokenId);
        if (msg.sender != owner && !_operatorApprovals[owner][msg.sender]) revert NotAuthorized();
        _tokenApprovals[tokenId] = spender;
        emit Approval(owner, spender, tokenId);
    }

    function setApprovalForAll(address operator, bool approved) external {
        _operatorApprovals[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function transferFrom(address from, address to, uint256 tokenId) public {
        _transfer(msg.sender, from, to, tokenId, false);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        safeTransferFrom(from, to, tokenId, "");
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes memory data) public {
        _transfer(msg.sender, from, to, tokenId, false);
        _checkReceiver(from, to, tokenId, data);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x01ffc9a7 || id == 0x80ac58cd || id == 0x5b5e139f;
    }

    // ---------------------------------------------------------------- vault-only

    function mint(address to, uint256 tokenId) external onlyVault {
        if (to == address(0)) revert ZeroAddress();
        if (_ownerOf[tokenId] != address(0)) revert NotAuthorized();
        unchecked {
            _balanceOf[to] += 1;
        }
        _ownerOf[tokenId] = to;
        emit Transfer(address(0), to, tokenId);
        _checkReceiver(address(0), to, tokenId, "");
    }

    /// @notice Emitted by the vault after a rip so marketplaces refresh the souvenir metadata.
    /// @dev Fix #19: clears the token approval so a standing marketplace approval cannot move the freshly ripped
    ///      souvenir, and emits TornWrapper so indexers and buyers can tell ripped packs apart.
    function notifyRipped(uint256 tokenId) external onlyVault {
        if (_tokenApprovals[tokenId] != address(0)) {
            delete _tokenApprovals[tokenId];
            emit Approval(_ownerOf[tokenId], address(0), tokenId);
        }
        emit TornWrapper(tokenId);
        emit MetadataUpdate(tokenId);
    }

    /// @notice True once the pack has been ripped (it is then a Torn-Wrapper souvenir).
    function isTornWrapper(uint256 tokenId) external view returns (bool ripped) {
        ownerOf(tokenId);
        (,,,,,, ripped,,,) = ShrinkPackVault(vault).seals(tokenId);
    }

    /// @notice "FACTORY_SEALED" or "TORN_WRAPPER_SOUVENIR" for marketplaces and buyers.
    function rippedStatus(uint256 tokenId) external view returns (string memory) {
        ownerOf(tokenId);
        (,,,,,, bool ripped,,,) = ShrinkPackVault(vault).seals(tokenId);
        return ripped ? "TORN_WRAPPER_SOUVENIR" : "FACTORY_SEALED";
    }

    // ---------------------------------------------------------------- internals

    function _transfer(address spender, address from, address to, uint256 tokenId, bool) internal {
        address owner = ownerOf(tokenId);
        if (owner != from) revert WrongFrom();
        if (to == address(0)) revert ZeroAddress();
        // Fix #16: a pack sent to a protocol contract could never be ripped (no contract can call ripSeal).
        if (to == vault || to == address(this)) revert ProtocolRecipient();
        {
            address streak = ShrinkPackVault(vault).streakVault();
            if (streak != address(0) && to == streak) revert ProtocolRecipient();
        }
        if (spender != owner && _tokenApprovals[tokenId] != spender && !_operatorApprovals[owner][spender]) {
            revert NotAuthorized();
        }
        delete _tokenApprovals[tokenId];
        unchecked {
            _balanceOf[from] -= 1;
            _balanceOf[to] += 1;
        }
        _ownerOf[tokenId] = to;
        emit Transfer(from, to, tokenId);

        // Settle streak rewards to the seller; the seal and its streak clock carry over to the buyer.
        address sv = ShrinkPackVault(vault).streakVault();
        if (sv != address(0)) IStreakTransferHook(sv).onPackTransfer(tokenId, from, to);
    }

    function _checkReceiver(address from, address to, uint256 tokenId, bytes memory data) internal {
        if (to.code.length == 0) return;
        (bool ok, bytes memory ret) =
            to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, tokenId, data));
        if (!ok || ret.length < 32 || abi.decode(ret, (bytes4)) != 0x150b7a02) revert UnsafeRecipient();
    }

    // ---------------------------------------------------------------- metadata

    function tokenURI(uint256 tokenId) external view returns (string memory) {
        ownerOf(tokenId);
        ShrinkPackVault v = ShrinkPackVault(vault);
        (
            uint64 sealedAtBlock,
            uint64 sealedAtTimestamp,
            uint8 sealTier,
            uint8 packMode,
            bytes32 contentHash,
            uint128 shrinkBurned,
            bool isRipped,
            uint64 rippedAtBlock,
            uint64 rippedAtTimestamp,
            uint128 finalStreakWeight
        ) = v.seals(tokenId);

        string memory svg = _svg(tokenId, sealedAtBlock, sealTier, packMode, isRipped, rippedAtBlock, sealedAtTimestamp, rippedAtTimestamp);
        string memory attrs = string.concat(
            '{"trait_type":"Status","value":"', isRipped ? "Torn Wrapper Souvenir" : "Factory Sealed", '"},',
            '{"trait_type":"Seal Tier","value":"', _tierName(sealTier), '"},',
            '{"trait_type":"Pack Mode","value":"', _modeName(packMode), '"},',
            '{"trait_type":"Sealed Block","value":', _u(sealedAtBlock), '},',
            '{"trait_type":"Ripped Block","value":', _u(rippedAtBlock), '},',
            '{"trait_type":"SHRINK Burned","value":', _u(uint256(shrinkBurned) / 1e18), '},',
            '{"trait_type":"Streak Days","value":', _u(_streakDays(sealedAtTimestamp, isRipped, rippedAtTimestamp)), '}'
        );
        string memory json = string.concat(
            '{"name":"Shrink Wrapped Pack #', _u(tokenId), '",',
            '"description":"Shrink Wrapped ($SHRINK) sealed pack on Ink. Sealed packs keep their Mint-in-Box streak when sold; ripping releases the contents and leaves a Torn-Wrapper Souvenir.",',
            '',
            '"content_hash":"', _hex(contentHash), '",',
            '"final_streak_weight":', _u(finalStreakWeight), ',',
            '"attributes":[', attrs, '],',
            '"image":"data:image/svg+xml;base64,', _b64(bytes(svg)), '"}'
        );
        return string.concat("data:application/json;base64,", _b64(bytes(json)));
    }

    function _streakDays(uint64 sealedAt, bool ripped, uint64 rippedAt) internal view returns (uint256) {
        uint256 end = ripped ? rippedAt : block.timestamp;
        if (end <= sealedAt) return 0;
        return (end - sealedAt) / 1 days;
    }

    function _tierName(uint8 t) internal pure returns (string memory) {
        if (t == 0) return "Standard Seal";
        if (t == 1) return "Blind Booster";
        return "Collector Slab";
    }

    function _modeName(uint8 m) internal pure returns (string memory) {
        if (m == 0) return "Open Contents";
        if (m == 1) return "Light Mystery";
        return "True Blind Pool";
    }

    function _svg(
        uint256 tokenId,
        uint64 sealedAtBlock,
        uint8 tier,
        uint8 mode,
        bool ripped,
        uint64 rippedAtBlock,
        uint64 sealedAt,
        uint64 rippedAt
    ) internal view returns (string memory) {
        string memory line1;
        string memory line2;
        if (ripped) {
            line1 = "TORN WRAPPER SOUVENIR";
            line2 = string.concat("SEALED #", _u(sealedAtBlock), unicode" → RIPPED #", _u(rippedAtBlock));
        } else {
            line1 = "FACTORY SEALED";
            line2 = string.concat(unicode"UNOPENED SINCE BLOCK #", _u(sealedAtBlock));
        }
        string memory state = ripped
            ? '<path d="M60 250 L150 215 L210 270 L300 220 L360 275 L450 225 L540 265" stroke="#22D3EE" stroke-width="6" fill="none" stroke-dasharray="18 10"/>'
            : '<rect x="70" y="70" width="460" height="460" rx="28" fill="none" stroke="#22D3EE" stroke-width="4" stroke-opacity="0.7"/><path d="M70 110 L530 110 M70 490 L530 490" stroke="#22D3EE" stroke-width="3" stroke-dasharray="10 8"/>';
        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" width="600" height="600" viewBox="0 0 600 600">',
            '<rect width="600" height="600" fill="#090714"/>',
            '<circle cx="300" cy="280" r="170" fill="none" stroke="#7132F5" stroke-width="14"/>',
            '<polygon points="300,140 410,280 300,420 190,280" fill="#7132F5" fill-opacity="0.85" stroke="#22D3EE" stroke-width="4"/>',
            '<polygon points="300,200 360,280 300,360 240,280" fill="#22D3EE" fill-opacity="0.55"/>',
            state,
            '<text x="300" y="40" fill="#22D3EE" font-family="monospace" font-size="22" text-anchor="middle">SHRINK WRAPPED PACK #',
            _u(tokenId),
            "</text>",
            '<text x="300" y="560" fill="#FFFFFF" font-family="monospace" font-size="22" text-anchor="middle">',
            line1,
            "</text>",
            '<text x="300" y="588" fill="#22D3EE" font-family="monospace" font-size="20" text-anchor="middle">',
            line2,
            unicode" · ",
            _tierName(tier),
            unicode" · ",
            _u(_streakDays(sealedAt, ripped, rippedAt)),
            " DAYS</text>",
            _modeTag(mode),
            "</svg>"
        );
    }

    function _modeTag(uint8 mode) internal pure returns (string memory) {
        return string.concat(
            '<text x="300" y="545" fill="#7132F5" font-family="monospace" font-size="0">', _modeName(mode), "</text>"
        );
    }

    // ---------------------------------------------------------------- string helpers

    function _u(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 n = v;
        uint256 len;
        while (n != 0) {
            len++;
            n /= 10;
        }
        bytes memory b = new bytes(len);
        while (v != 0) {
            len--;
            b[len] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(b);
    }

    function _hex(bytes32 v) internal pure returns (string memory) {
        bytes16 symbols = "0123456789abcdef";
        bytes memory out = new bytes(66);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i; i < 32; ++i) {
            out[2 + 2 * i] = symbols[uint8(v[i]) >> 4];
            out[3 + 2 * i] = symbols[uint8(v[i]) & 0x0f];
        }
        return string(out);
    }

    function _b64(bytes memory data) internal pure returns (string memory) {
        if (data.length == 0) return "";
        string memory table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        uint256 encodedLen = 4 * ((data.length + 2) / 3);
        string memory result = new string(encodedLen + 32);
        assembly {
            mstore(result, encodedLen)
            let tablePtr := add(table, 1)
            let dataPtr := data
            let endPtr := add(dataPtr, mload(data))
            let resultPtr := add(result, 32)
            for {} lt(dataPtr, endPtr) {} {
                dataPtr := add(dataPtr, 3)
                let input := mload(dataPtr)
                mstore8(resultPtr, mload(add(tablePtr, and(shr(18, input), 0x3F))))
                resultPtr := add(resultPtr, 1)
                mstore8(resultPtr, mload(add(tablePtr, and(shr(12, input), 0x3F))))
                resultPtr := add(resultPtr, 1)
                mstore8(resultPtr, mload(add(tablePtr, and(shr(6, input), 0x3F))))
                resultPtr := add(resultPtr, 1)
                mstore8(resultPtr, mload(add(tablePtr, and(input, 0x3F))))
                resultPtr := add(resultPtr, 1)
            }
            switch mod(mload(data), 3)
            case 1 { mstore(sub(resultPtr, 2), shl(240, 0x3d3d)) }
            case 2 { mstore(sub(resultPtr, 1), shl(248, 0x3d)) }
        }
        return result;
    }
}
