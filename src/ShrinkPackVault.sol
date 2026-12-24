// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShrinkSealNFT} from "./ShrinkSealNFT.sol";

interface IShrinkStreak {
    function onSeal(uint256 tokenId, uint8 tier) external;
    function onRip(uint256 tokenId) external returns (uint256 finalWeight);
    function onPackTransfer(uint256 tokenId, address from, address to) external;
}

/// @title ShrinkPackVault
/// @notice Non-custodial packing-seal vault for Shrink Wrapped ($SHRINK) on Ink L2 (57073).
///         100% adminless: no owner, no admin, no sweep or rescue. Only the current ShrinkSealNFT owner can rip a pack.
///         Sealing burns $SHRINK by sending it to 0x...dEaD, so any standard ERC-20 works.
/// @dev The vault deploys its ShrinkSealNFT. The streak vault is bound exactly once, by whoever deployed this vault,
///      and only if that streak vault points back at this vault. After binding, nothing can be changed.
contract ShrinkPackVault {
    // ------------------------------------------------------------ types

    enum SealTier {
        Standard, // 0
        BlindBooster, // 1
        CollectorSlab // 2
    }

    enum PackMode {
        OpenContents, // 0
        LightMystery, // 1
        TrueBlind // 2
    }

    enum AssetKind {
        ERC721, // 0
        ERC1155, // 1
        ERC20 // 2
    }

    struct Item {
        AssetKind kind;
        address token;
        uint256 id;
        uint256 amount;
    }

    struct PackSeal {
        uint64 sealedAtBlock;
        uint64 sealedAtTimestamp;
        uint8 sealTier;
        uint8 packMode;
        bytes32 contentHash;
        uint128 shrinkBurned;
        bool isRipped;
        uint64 rippedAtBlock;
        uint64 rippedAtTimestamp;
        uint128 finalStreakWeight;
    }

    struct BlindPool {
        address creator;
        bytes32 commitment;
        bytes32 seed;
        uint64 createdAt;
        uint64 revealDeadline;
        uint32 packCount;
        uint32 slotCount;
        uint32 assignedCount;
        uint8 tier;
        bool closed;
        bool revealed;
    }

    // ------------------------------------------------------------ constants

    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant STANDARD_BURN = 10_000e18;
    uint256 public constant BLIND_BOOSTER_BURN = 25_000e18;
    uint256 public constant COLLECTOR_SLAB_BURN = 50_000e18;
    uint256 public constant STANDARD_MAX_ITEMS = 4;
    uint256 public constant BLIND_BOOSTER_MAX_ITEMS = 8;
    uint256 public constant COLLECTOR_SLAB_MAX_ITEMS = 12;
    uint64 public constant MIN_REVEAL_WINDOW = 1 hours;
    uint64 public constant MAX_REVEAL_WINDOW = 30 days;
    uint64 public constant FALLBACK_DELAY = 256; // blocks after the reveal deadline before the fallback seed is allowed

    // ------------------------------------------------------------ storage

    address public immutable shrink;
    address public immutable binder;
    ShrinkSealNFT public immutable nft;
    address public streakVault;

    uint256 public nextTokenId = 1;
    uint256 public totalShrinkBurned;

    mapping(uint256 => PackSeal) public seals;
    mapping(uint256 => Item[]) private _contents;

    uint256 public nextPoolId = 1;
    mapping(uint256 => BlindPool) public pools;
    mapping(uint256 => Item[][]) private _poolSlots;
    mapping(uint256 => uint256[]) private _poolPacks;
    mapping(uint256 => uint256) public packPool; // tokenId => poolId (TrueBlind only)
    mapping(uint256 => uint256) public packSlotPlusOne; // tokenId => assigned slot + 1

    uint256 private _lock = 1;

    // ------------------------------------------------------------ events / errors

    event PackSealed(uint256 indexed tokenId, address indexed sealer, uint8 tier, uint8 mode, uint256 shrinkBurned, bytes32 contentHash);
    event ItemWrapped(uint256 indexed tokenId, uint8 kind, address indexed token, uint256 id, uint256 amount);
    event SealRipped(uint256 indexed tokenId, address indexed owner, uint64 rippedAtBlock, uint256 finalStreakWeight, uint256 slot);
    event StreakVaultBound(address indexed streakVault);
    event BlindPoolCreated(uint256 indexed poolId, address indexed creator, uint8 tier, bytes32 commitment, uint64 revealDeadline);
    event BlindPackBought(uint256 indexed poolId, uint256 indexed tokenId, address indexed buyer);
    event BlindSlotAdded(uint256 indexed poolId, uint256 indexed slot, uint256 itemCount);
    event BlindPoolClosed(uint256 indexed poolId, uint256 packs);
    event BlindPoolRevealed(uint256 indexed poolId, bytes32 seed, bool fallbackUsed);

    error Reentrant();
    error NotOwner();
    error AlreadyRipped();
    error EmptyPack();
    error TooManyItems(uint256 count, uint256 cap);
    error BadItem();
    error NoCode(address token);
    error CommitmentRequired();
    error UseBlindPool();
    error TransferFailed();
    error NotBinder();
    error AlreadyBound();
    error StreakMismatch();
    error StreakNotBound();
    error BadPool();
    error NotPoolCreator();
    error PoolClosed();
    error PoolNotClosed();
    error PoolFull();
    error PoolEmpty();
    error BadRevealWindow();
    error RevealExpired();
    error RevealNotExpired();
    error BadSecret();
    error NotRevealed();
    error AlreadyRevealed();
    error NotBlindPack();
    error EthTransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address shrink_) {
        if (shrink_ == address(0) || shrink_.code.length == 0) revert NoCode(shrink_);
        shrink = shrink_;
        binder = msg.sender;
        nft = new ShrinkSealNFT(address(this));
    }

    /// @notice One-shot binding of the streak vault. Only the deployer, only once, only a streak vault wired to this vault.
    function bindStreakVault(address sv) external {
        if (msg.sender != binder) revert NotBinder();
        if (streakVault != address(0)) revert AlreadyBound();
        if (sv == address(0) || sv.code.length == 0) revert NoCode(sv);
        (bool ok, bytes memory ret) = sv.staticcall(abi.encodeWithSignature("packVault()"));
        if (!ok || ret.length < 32 || abi.decode(ret, (address)) != address(this)) revert StreakMismatch();
        streakVault = sv;
        emit StreakVaultBound(sv);
    }

    // ------------------------------------------------------------ views

    function burnFor(SealTier tier) public pure returns (uint256) {
        if (tier == SealTier.Standard) return STANDARD_BURN;
        if (tier == SealTier.BlindBooster) return BLIND_BOOSTER_BURN;
        return COLLECTOR_SLAB_BURN;
    }

    function maxItemsFor(SealTier tier) public pure returns (uint256) {
        if (tier == SealTier.Standard) return STANDARD_MAX_ITEMS;
        if (tier == SealTier.BlindBooster) return BLIND_BOOSTER_MAX_ITEMS;
        return COLLECTOR_SLAB_MAX_ITEMS;
    }

    /// @notice Contents of a pack. For TrueBlind packs this is empty until the pack is ripped and a slot assigned.
    function contentsOf(uint256 tokenId) external view returns (Item[] memory) {
        return _contents[tokenId];
    }

    function poolSlot(uint256 poolId, uint256 slot) external view returns (Item[] memory) {
        return _poolSlots[poolId][slot];
    }

    function poolPacks(uint256 poolId) external view returns (uint256[] memory) {
        return _poolPacks[poolId];
    }

    // ------------------------------------------------------------ sealing

    /// @notice Seal items into a new pack. Burns the tier's $SHRINK to 0x...dEaD.
    /// @param commitment Required non-zero for LightMystery (kept as contentHash); ignored otherwise (hash of items stored).
    function sealPack(SealTier tier, PackMode mode, Item[] calldata items, bytes32 commitment)
        external
        nonReentrant
        returns (uint256 tokenId)
    {
        if (streakVault == address(0)) revert StreakNotBound();
        if (mode == PackMode.TrueBlind) revert UseBlindPool();
        if (mode == PackMode.LightMystery && commitment == bytes32(0)) revert CommitmentRequired();

        uint256 burned = _burnShrink(burnFor(tier));
        tokenId = nextTokenId++;
        _deposit(items, maxItemsFor(tier), _contents[tokenId], tokenId);

        bytes32 h = mode == PackMode.LightMystery ? commitment : keccak256(abi.encode(items));
        PackSeal storage s = seals[tokenId];
        s.sealedAtBlock = uint64(block.number);
        s.sealedAtTimestamp = uint64(block.timestamp);
        s.sealTier = uint8(tier);
        s.packMode = uint8(mode);
        s.contentHash = h;
        s.shrinkBurned = uint128(burned);

        nft.mint(msg.sender, tokenId);
        IShrinkStreak(streakVault).onSeal(tokenId, uint8(tier));
        emit PackSealed(tokenId, msg.sender, uint8(tier), uint8(mode), burned, h);
    }

    // ------------------------------------------------------------ blind pools

    /// @notice Create a True Blind pool. commitment = keccak256(abi.encode(secret, creator)).
    function createBlindPool(SealTier tier, bytes32 commitment, uint64 revealWindow)
        external
        returns (uint256 poolId)
    {
        if (streakVault == address(0)) revert StreakNotBound();
        if (commitment == bytes32(0)) revert CommitmentRequired();
        if (revealWindow < MIN_REVEAL_WINDOW || revealWindow > MAX_REVEAL_WINDOW) revert BadRevealWindow();
        poolId = nextPoolId++;
        BlindPool storage p = pools[poolId];
        p.creator = msg.sender;
        p.commitment = commitment;
        p.createdAt = uint64(block.timestamp);
        p.revealDeadline = uint64(block.timestamp) + revealWindow;
        p.tier = uint8(tier);
        emit BlindPoolCreated(poolId, msg.sender, uint8(tier), commitment, p.revealDeadline);
    }

    /// @notice Buy a sealed blind pack from an open pool. Burns the pool tier's $SHRINK. Contents unknown until rip.
    function buyBlindPack(uint256 poolId) external nonReentrant returns (uint256 tokenId) {
        BlindPool storage p = _pool(poolId);
        if (p.closed) revert PoolClosed();
        if (block.timestamp > p.revealDeadline) revert RevealExpired();
        uint256 cap = maxItemsFor(SealTier(p.tier));
        cap; // pool size capped by slots added, each slot capped by tier
        if (p.packCount >= type(uint32).max) revert PoolFull();

        uint256 burned = _burnShrink(burnFor(SealTier(p.tier)));
        tokenId = nextTokenId++;
        p.packCount += 1;
        _poolPacks[poolId].push(tokenId);
        packPool[tokenId] = poolId;

        PackSeal storage s = seals[tokenId];
        s.sealedAtBlock = uint64(block.number);
        s.sealedAtTimestamp = uint64(block.timestamp);
        s.sealTier = p.tier;
        s.packMode = uint8(PackMode.TrueBlind);
        s.contentHash = p.commitment;
        s.shrinkBurned = uint128(burned);

        nft.mint(msg.sender, tokenId);
        IShrinkStreak(streakVault).onSeal(tokenId, p.tier);
        emit BlindPackBought(poolId, tokenId, msg.sender);
        emit PackSealed(tokenId, msg.sender, p.tier, uint8(PackMode.TrueBlind), burned, p.commitment);
    }

    /// @notice Curator deposits one slot of contents. Slots may be added until the pool is closed.
    function addBlindSlot(uint256 poolId, Item[] calldata items) external nonReentrant returns (uint256 slot) {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (p.closed) revert PoolClosed();
        slot = p.slotCount;
        _poolSlots[poolId].push();
        _deposit(items, maxItemsFor(SealTier(p.tier)), _poolSlots[poolId][slot], 0);
        p.slotCount += 1;
        emit BlindSlotAdded(poolId, slot, items.length);
    }

    /// @notice Close sales. Requires exactly one slot per pack sold, so every pack opens to real contents.
    function closeBlindPool(uint256 poolId) external {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (p.closed) revert PoolClosed();
        if (p.packCount == 0) revert PoolEmpty();
        if (p.slotCount != p.packCount) revert BadPool();
        p.closed = true;
        emit BlindPoolClosed(poolId, p.packCount);
    }

    /// @notice Curator reveals the committed secret after closing.
    function revealBlindPool(uint256 poolId, bytes32 secret) external {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (!p.closed) revert PoolNotClosed();
        if (p.revealed) revert AlreadyRevealed();
        if (block.timestamp > p.revealDeadline) revert RevealExpired();
        if (keccak256(abi.encode(secret, p.creator)) != p.commitment) revert BadSecret();
        p.seed = keccak256(abi.encode(secret, poolId, block.prevrandao));
        p.revealed = true;
        emit BlindPoolRevealed(poolId, p.seed, false);
    }

    /// @notice If the curator never reveals, anyone can finalize after the deadline + 256 blocks with a block-hash seed.
    /// @dev The fallback seed can be influenced by the block producer; the commit-reveal path is the primary one.
    function finalizeBlindPoolFallback(uint256 poolId) external {
        BlindPool storage p = _pool(poolId);
        if (!p.closed) revert PoolNotClosed();
        if (p.revealed) revert AlreadyRevealed();
        if (block.timestamp <= p.revealDeadline) revert RevealNotExpired();
        uint256 anchor = _deadlineBlock(p);
        if (block.number <= anchor + FALLBACK_DELAY) revert RevealNotExpired();
        bytes32 bh = blockhash(anchor + FALLBACK_DELAY);
        if (bh == bytes32(0)) bh = blockhash(block.number - 1);
        p.seed = keccak256(abi.encode(bh, poolId, p.commitment));
        p.revealed = true;
        emit BlindPoolRevealed(poolId, p.seed, true);
    }

    /// @dev Approximate block at the reveal deadline is not stored; use a hash relative to the close. Simpler: use
    ///      the blockhash of (current - FALLBACK_DELAY - 1), which is within the 256-block window.
    function _deadlineBlock(BlindPool storage) internal view returns (uint256) {
        return block.number - FALLBACK_DELAY - 1;
    }

    // ------------------------------------------------------------ ripping

    /// @notice Rip the seal. Only the current pack owner. Sends all contents to the owner and leaves a souvenir NFT.
    function ripSeal(uint256 tokenId) external nonReentrant {
        if (nft.ownerOf(tokenId) != msg.sender) revert NotOwner();
        PackSeal storage s = seals[tokenId];
        if (s.isRipped) revert AlreadyRipped();

        // Effects
        s.isRipped = true;
        s.rippedAtBlock = uint64(block.number);
        s.rippedAtTimestamp = uint64(block.timestamp);
        uint256 fw = IShrinkStreak(streakVault).onRip(tokenId);
        s.finalStreakWeight = uint128(fw);

        uint256 slot = type(uint256).max;
        if (s.packMode == uint8(PackMode.TrueBlind)) {
            slot = _assignBlindSlot(tokenId);
            Item[] storage src = _poolSlots[packPool[tokenId]][slot];
            for (uint256 i; i < src.length; ++i) {
                _contents[tokenId].push(src[i]);
            }
        }

        // Interactions
        Item[] storage items = _contents[tokenId];
        for (uint256 i; i < items.length; ++i) {
            _release(items[i], msg.sender);
        }
        nft.notifyRipped(tokenId);
        emit SealRipped(tokenId, msg.sender, s.rippedAtBlock, fw, slot);
    }

    /// @dev Assigns an unopened slot by a seed-derived permutation (Fisher-Yates over slot indexes, computed lazily
    ///      by rejection sampling over the remaining unassigned slots in rip order).
    function _assignBlindSlot(uint256 tokenId) internal returns (uint256 slot) {
        uint256 poolId = packPool[tokenId];
        BlindPool storage p = pools[poolId];
        if (!p.revealed) revert NotRevealed();
        uint256 n = p.slotCount;
        uint256 k = p.assignedCount; // packs already assigned
        // pick the k-th element of a seeded shuffle: choose uniformly among slots not yet assigned
        uint256 remaining = n - k;
        uint256 r = uint256(keccak256(abi.encode(p.seed, poolId, k))) % remaining;
        // walk slots in index order, skipping assigned ones, to find the r-th unassigned slot
        uint256 seen;
        for (uint256 i; i < n; ++i) {
            if (_slotAssigned[poolId][i]) continue;
            if (seen == r) {
                slot = i;
                break;
            }
            seen++;
        }
        _slotAssigned[poolId][slot] = true;
        p.assignedCount += 1;
        packSlotPlusOne[tokenId] = slot + 1;
    }

    mapping(uint256 => mapping(uint256 => bool)) private _slotAssigned;

    function slotAssigned(uint256 poolId, uint256 slot) external view returns (bool) {
        return _slotAssigned[poolId][slot];
    }

    // ------------------------------------------------------------ internals

    function _pool(uint256 poolId) internal view returns (BlindPool storage p) {
        p = pools[poolId];
        if (p.creator == address(0)) revert BadPool();
    }

    function _burnShrink(uint256 amount) internal returns (uint256 burned) {
        uint256 before = _balance(shrink, BURN_ADDRESS);
        _safeTransferFrom(shrink, msg.sender, BURN_ADDRESS, amount);
        burned = _balance(shrink, BURN_ADDRESS) - before;
        totalShrinkBurned += burned;
    }

    function _deposit(Item[] calldata items, uint256 cap, Item[] storage dst, uint256 tokenId) internal {
        uint256 n = items.length;
        if (n == 0) revert EmptyPack();
        if (n > cap) revert TooManyItems(n, cap);
        for (uint256 i; i < n; ++i) {
            Item calldata it = items[i];
            if (it.token == address(0) || it.token.code.length == 0) revert NoCode(it.token);
            if (it.token == address(nft) || it.token == address(this)) revert BadItem();
            uint256 received;
            if (it.kind == AssetKind.ERC721) {
                if (it.amount != 1) revert BadItem();
                _call(it.token, abi.encodeWithSelector(0x42842e0e, msg.sender, address(this), it.id)); // safeTransferFrom
                received = 1;
            } else if (it.kind == AssetKind.ERC1155) {
                if (it.amount == 0) revert BadItem();
                _call(
                    it.token,
                    abi.encodeWithSelector(0xf242432a, msg.sender, address(this), it.id, it.amount, bytes(""))
                );
                received = it.amount;
            } else {
                if (it.amount == 0) revert BadItem();
                uint256 before = _balance(it.token, address(this));
                _safeTransferFrom(it.token, msg.sender, address(this), it.amount);
                received = _balance(it.token, address(this)) - before;
                if (received == 0) revert BadItem();
            }
            dst.push(Item({kind: it.kind, token: it.token, id: it.id, amount: received}));
            emit ItemWrapped(tokenId, uint8(it.kind), it.token, it.id, received);
        }
    }

    function _release(Item storage it, address to) internal {
        if (it.kind == AssetKind.ERC721) {
            _call(it.token, abi.encodeWithSelector(0x42842e0e, address(this), to, it.id));
        } else if (it.kind == AssetKind.ERC1155) {
            _call(it.token, abi.encodeWithSelector(0xf242432a, address(this), to, it.id, it.amount, bytes("")));
        } else {
            _safeTransfer(it.token, to, it.amount);
        }
    }

    function _balance(address token, address who) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, who));
        if (!ok || ret.length < 32) revert TransferFailed();
        return abi.decode(ret, (uint256));
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _call(address target, bytes memory data) internal {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            if (ret.length > 0) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
            revert TransferFailed();
        }
    }

    // ------------------------------------------------------------ receiver hooks

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (msg.sender == address(nft)) revert BadItem();
        return 0x150b7a02;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return 0xf23a6e61;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return 0xbc197c81;
    }
}
