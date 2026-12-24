// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShrinkSealNFT} from "./ShrinkSealNFT.sol";

interface IShrinkStreak {
    function onSeal(uint256 tokenId, uint8 tier) external;
    function onRip(uint256 tokenId) external returns (uint256 finalWeight);
    function onPackTransfer(uint256 tokenId, address from, address to) external;
    function onBlindPoolClosed(uint256[] calldata tokenIds) external;
    function eligibleCollection(address collection) external view returns (bool);
    function requireEligibleAsset() external view returns (bool);
}

/// @title ShrinkPackVault
/// @notice Non-custodial packing-seal vault for Shrink Wrapped ($SHRINK) on Ink L2 (57073).
///         100% adminless: no owner, no admin, no sweep or rescue. Only the current ShrinkSealNFT owner can rip a pack.
///         Sealing burns $SHRINK by sending it to 0x...dEaD, so any standard ERC-20 works.
///         Sealing is permissionless: any Ink ERC-721 / ERC-1155 / ERC-20 can be sealed. The QUOTRONS-ecosystem
///         allowlist in ShrinkStreakVault only affects streak-reward eligibility, never custody.
/// @dev The vault deploys its ShrinkSealNFT. The streak vault is bound exactly once, by whoever deployed this vault,
///      and only if that streak vault points back at this vault. After binding, nothing can be changed.
///
///      Ripping (fix #7): `ripSeal` is the one-call happy path and reverts if any item cannot be delivered.
///      `ripSealPartial` marks the pack ripped (assigning its blind slot) and delivers every item that can be
///      delivered, leaving failed items pending. Pending items belong to the RIPPER (`ripper[tokenId]`, the owner who
///      ripped), never to a later buyer of the torn-wrapper souvenir, and are retried with `releaseItems`.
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
        uint64 revealDeadline; // SALES deadline: no purchases after this
        uint32 packCount;
        uint32 slotCount;
        uint32 assignedCount;
        uint8 tier;
        bool closed;
        bool revealed;
    }

    /// @dev v1.1 blind-pool timing/entropy state (separate mapping keeps the pools() tuple unchanged).
    struct PoolExt {
        uint64 closedBlock;
        uint64 entropyBlock; // pre-committed future block whose hash seeds the reveal
        uint64 revealDeadline2; // curator reveal deadline (timestamp); fallback allowed after it
        uint64 fallbackArmBlock; // block in which the fallback was armed (0 = not armed)
        uint64 fallbackEntropyBlock; // future block fixed when the fallback is armed
        bool fallbackArmed;
        bool entropyPinned;
        bytes32 pinnedEntropy;
        uint16 poolProfileBps; // cached at close so streakProfileBps is O(1) per pack
        bool profileCached;
        bytes32 fallbackMix; // skipped fallback windows fold in the expired block NUMBER (hash is gone)
    }

    /// @dev Sales / batched-close / fallback-pin state. Kept off PoolExt so the pools-era getter stays small.
    struct PoolClose {
        bool salesOpen;
        bool closeComplete;
        uint32 profileCursor;
        uint32 closeCursor;
        bool walkAllEligible;
        bool walkAllBoost;
        bool fallbackEntropyPinned;
        bytes32 pinnedFallbackEntropy;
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
    /// @notice Blocks after the curator reveal deadline before the fallback may be ARMED.
    uint64 public constant FALLBACK_DELAY = 256;
    /// @notice Blocks ahead that the reveal entropy block is fixed at close / fallback arm.
    uint64 public constant ENTROPY_DELAY = 5;
    /// @notice Extra time the curator gets to reveal after the pool closes (separate from the sales deadline).
    uint64 public constant REVEAL_GRACE = 1 days;
    /// @notice Max packs (== max slots used) per blind pool.
    uint32 public constant MAX_POOL_PACKS = 1024;
    /// @notice Max slots per blind pool including surplus.
    uint32 public constant MAX_POOL_SLOTS = 2048;
    /// @notice Slots inspected per close-progress call while caching the pool streak profile.
    ///         Sized so a worst-case Collector Slab slot (12 Hardwired QUOTRON probes) stays under the
    ///         Ink EIP-7825 per-transaction cap of 16,777,216 gas with cold storage.
    uint256 public constant MAX_PROFILE_SLOTS = 4;
    /// @notice Packs registered with the streak vault per close-progress call.
    uint256 public constant MAX_CLOSE_PACKS = 64;
    /// @notice Fisher-Yates positions advanced per `advanceShuffle` / rip / surplus recovery.
    uint256 public constant MAX_SHUFFLE_STEPS = 200;
    /// @notice Gas cap on `hardwiredOwnerOf` so a proxy change cannot burn the caller.
    uint256 public constant HARDWIRED_PROBE_GAS = 100_000;
    /// @notice Gas forwarded to each item transfer in the partial-rip / retry paths, so a gas-burning token
    ///         cannot block the other items.
    uint256 public constant RELEASE_GAS_LIMIT = 400_000;
    /// @dev EIP-2935 historical block hash contract (live on Ink; serves ~8,191 blocks of history).
    address public constant HISTORY_STORAGE = 0x0000F90827F1C53a10cb7A02335B175320002935;

    address public constant HARDWIRED_QUOTRONS = 0x69b56842c64bBEAa58A7B7659761059E34147Be1;
    address public constant TEMPLARS_OF_THE_STORM = 0x46625E7de9894D83fca49E79cB53B5C25550cE99;
    address public constant PRTSCN = 0x3eA71c6abDE8a1b3CF6E5683761a7378B4e9E448;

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
    mapping(uint256 => PoolExt) public poolExt;
    mapping(uint256 => PoolClose) public poolClose;
    mapping(uint256 => Item[][]) private _poolSlots;
    mapping(uint256 => uint256[]) private _poolPacks;
    mapping(uint256 => uint256) public packPool; // tokenId => poolId (TrueBlind only)
    mapping(uint256 => uint256) public packSlotPlusOne; // tokenId => assigned slot + 1
    mapping(uint256 => uint256) public packIndexPlusOne; // tokenId => index in its pool + 1
    /// @dev Lazy Fisher-Yates swap table per pool: value stored is slot + 1 (0 = identity).
    mapping(uint256 => mapping(uint256 => uint256)) private _fy;
    mapping(uint256 => mapping(uint256 => bool)) public surplusSlotRecovered;
    mapping(uint256 => mapping(uint256 => mapping(uint256 => bool))) public surplusItemRecovered;

    // rip escape hatch (fix #7)
    mapping(uint256 => address) public ripper;
    mapping(uint256 => mapping(uint256 => bool)) public itemReleased;
    mapping(uint256 => uint256) public pendingItemCount;

    uint256 private _lock = 1;

    // direct-push ERC-721 staging (ERC721-C / Transfer-Validator collections such as Hardwired QUOTRONS)
    /// @notice token => tokenId => holder who pushed the NFT directly into this vault and has not yet sealed or
    ///         withdrawn it. A staged NFT can only be sealed by, or returned to, that holder.
    mapping(address token => mapping(uint256 tokenId => address depositor)) public stagedERC721Owner;
    /// @dev Expected (token, id) while _deposit is pulling an ERC-721 with its own safeTransferFrom, so only
    ///      that callback is treated as the vault's pull. Any other NFT arriving in the same window is staged
    ///      or rejected under the normal direct-push rules.
    address private _pullToken;
    uint256 private _pullTokenId;

    // ------------------------------------------------------------ events / errors

    event PackSealed(uint256 indexed tokenId, address indexed sealer, uint8 tier, uint8 mode, uint256 shrinkBurned, bytes32 contentHash);
    event ItemWrapped(uint256 indexed tokenId, uint8 kind, address indexed token, uint256 id, uint256 amount);
    event SealRipped(uint256 indexed tokenId, address indexed owner, uint64 rippedAtBlock, uint256 finalStreakWeight, uint256 slot);
    event ItemReleased(uint256 indexed tokenId, uint256 indexed index, address indexed to);
    event ItemReleaseFailed(uint256 indexed tokenId, uint256 indexed index);
    event StreakVaultBound(address indexed streakVault);
    event BlindPoolCreated(uint256 indexed poolId, address indexed creator, uint8 tier, bytes32 commitment, uint64 revealDeadline);
    event BlindPackBought(uint256 indexed poolId, uint256 indexed tokenId, address indexed buyer);
    event BlindSlotAdded(uint256 indexed poolId, uint256 indexed slot, uint256 itemCount);
    event BlindSalesOpened(uint256 indexed poolId, uint256 slotCount);
    event BlindPoolClosed(uint256 indexed poolId, uint256 packs, uint256 entropyBlock, uint64 revealDeadline2);
    event BlindPoolCloseProgress(uint256 indexed poolId, uint256 profileCursor, uint256 closeCursor, bool closeComplete);
    event BlindPoolRevealed(uint256 indexed poolId, bytes32 seed, bool fallbackUsed);
    event FallbackArmed(uint256 indexed poolId, uint64 armBlock, uint64 fallbackEntropyBlock);
    event EntropyPinned(uint256 indexed poolId, bytes32 entropy);
    event FallbackEntropyPinned(uint256 indexed poolId, bytes32 entropy);
    event ShuffleAdvanced(uint256 indexed poolId, uint256 progress);
    event BlindSlotBound(uint256 indexed poolId, uint256 indexed tokenId, uint256 packIndex, uint256 slot);
    event SurplusSlotRecovered(uint256 indexed poolId, uint256 indexed slot, address indexed creator);
    event SurplusItemRecovered(uint256 indexed poolId, uint256 indexed slot, uint256 indexed index, address to);
    event SurplusItemRecoverFailed(uint256 indexed poolId, uint256 indexed slot, uint256 indexed index);
    event ERC721Staged(address indexed depositor, address indexed token, uint256 indexed tokenId);
    event ERC721Unstaged(address indexed depositor, address indexed token, uint256 indexed tokenId);

    error Reentrant();
    error NotOwner();
    error NotRipper();
    error AlreadyRipped();
    error NotRipped();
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
    error EntropyNotReady();
    error FallbackNotArmed();
    error SalesNotEnded();
    error NothingSurplus();
    error AlreadyRecovered();
    error NotSurplusSlot();
    error BadIndex();
    error DirectPushOnly();
    error AlreadyStaged();
    error NotStagedOwner();
    error StagedAssetMissing();
    error SalesStarted();
    error SalesNotOpen();
    error CloseIncomplete();
    error ShuffleNotReady();
    error EntropyExpired();
    error InsufficientGas();
    error BadRecipient();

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
    ///         After a rip this lists the items the pack held (released or still pending), not what is still inside.
    /// @dev LightMystery is a display hint only: contents are public and the commitment is not verified (audit #21).
    function contentsOf(uint256 tokenId) external view returns (Item[] memory) {
        return _contents[tokenId];
    }

    function poolSlot(uint256 poolId, uint256 slot) external view returns (Item[] memory) {
        return _poolSlots[poolId][slot];
    }

    function poolPacks(uint256 poolId) external view returns (uint256[] memory) {
        return _poolPacks[poolId];
    }

    function salesOpen(uint256 poolId) external view returns (bool) {
        return poolClose[poolId].salesOpen;
    }

    function closeComplete(uint256 poolId) external view returns (bool) {
        return poolClose[poolId].closeComplete;
    }

    function isBlindPack(uint256 tokenId) external view returns (bool) {
        return seals[tokenId].packMode == uint8(PackMode.TrueBlind);
    }

    /// @notice Items of a ripped pack not yet delivered (still held for the ripper).
    function pendingItems(uint256 tokenId) external view returns (uint256[] memory indexes) {
        Item[] storage items = _contents[tokenId];
        uint256 n = items.length;
        uint256 c = pendingItemCount[tokenId];
        indexes = new uint256[](c);
        uint256 k;
        for (uint256 i; i < n && k < c; ++i) {
            if (!itemReleased[tokenId][i]) indexes[k++] = i;
        }
    }

    // ------------------------------------------------------------ streak profile (QUOTRONS allowlist)

    /// @notice Streak profile of a pack in bps: 0 = earns nothing (allowlist on and no eligible asset),
    ///         10_000 = eligible, 12_500 = eligible and boosted (Hardwired QUOTRON + Templars or PRTSCN).
    /// @dev Blind packs: before the pool closes contents are unknown, so profile is 0 when the allowlist is required.
    ///      At close, a blind pack takes the pool-wide profile: eligible only if EVERY slot holds an eligible asset,
    ///      boosted only if every slot is boosted. Conservative, so spam slots can never earn streak rewards.
    function streakProfileBps(uint256 tokenId) external view returns (uint256) {
        PackSeal storage s = seals[tokenId];
        if (s.sealedAtTimestamp == 0) return 0;
        IShrinkStreak sv = IShrinkStreak(streakVault);
        bool required = sv.requireEligibleAsset();
        if (s.packMode == uint8(PackMode.TrueBlind)) {
            uint256 poolId = packPool[tokenId];
            BlindPool storage p = pools[poolId];
            if (!p.closed) return required ? 0 : 10_000;
            PoolExt storage x = poolExt[poolId];
            if (x.profileCached) return x.poolProfileBps;
            return _poolProfileBps(poolId, required, sv);
        }
        (bool el, bool bo) = _profileOfItems(_contents[tokenId], sv);
        if (el) return bo ? 12_500 : 10_000;
        return required ? 0 : 10_000;
    }

    function _profileOfItems(Item[] storage items, IShrinkStreak sv) internal view returns (bool eligible, bool boost) {
        bool hasQ;
        bool hasPartner;
        for (uint256 i; i < items.length; ++i) {
            if (items[i].kind == AssetKind.ERC20) continue; // liquid ERC-404 $QUOTRON is not a Hardwired terminal
            address t = items[i].token;
            if (t == HARDWIRED_QUOTRONS) {
                // Live collection reports hardwired terminals via hardwiredOwnerOf; address alone is not enough.
                if (_isHardwiredQuotron(items[i].id)) {
                    hasQ = true;
                    if (sv.eligibleCollection(t)) eligible = true;
                }
            } else if (sv.eligibleCollection(t)) {
                eligible = true;
            }
            if (t == TEMPLARS_OF_THE_STORM || t == PRTSCN) hasPartner = true;
        }
        boost = eligible && hasQ && hasPartner;
    }

    function _isHardwiredQuotron(uint256 id) internal view returns (bool) {
        address target = HARDWIRED_QUOTRONS;
        bytes memory data = abi.encodeWithSelector(0x3ce89687, id); // hardwiredOwnerOf(uint256)
        bool ok;
        uint256 retSize;
        uint256 word;
        uint256 gasLimit = HARDWIRED_PROBE_GAS;
        assembly {
            ok := staticcall(gasLimit, target, add(data, 32), mload(data), 0, 0)
            retSize := returndatasize()
            if iszero(lt(retSize, 32)) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        if (!ok || retSize < 32) return false;
        // While sealed the vault is the owner; a non-hardwired terminal reports address(0).
        return address(uint160(word)) != address(0);
    }

    function _poolProfileBps(uint256 poolId, bool required, IShrinkStreak sv) internal view returns (uint256) {
        uint256 n = pools[poolId].slotCount;
        bool allEligible = n > 0;
        bool allBoost = n > 0;
        for (uint256 i; i < n; ++i) {
            (bool e, bool b) = _profileOfItems(_poolSlots[poolId][i], sv);
            if (!e) allEligible = false;
            if (!b) allBoost = false;
        }
        if (allEligible) return allBoost ? 12_500 : 10_000;
        return required ? 0 : 10_000;
    }

    // ------------------------------------------------------------ sealing

    /// @notice Seal items into a new pack. Burns the tier's $SHRINK to 0x...dEaD. Permissionless for any Ink assets.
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
    /// @param salesWindow Time during which packs can be bought (revealDeadline = sales deadline).
    function createBlindPool(SealTier tier, bytes32 commitment, uint64 salesWindow)
        external
        nonReentrant
        returns (uint256 poolId)
    {
        if (streakVault == address(0)) revert StreakNotBound();
        if (commitment == bytes32(0)) revert CommitmentRequired();
        if (salesWindow < MIN_REVEAL_WINDOW || salesWindow > MAX_REVEAL_WINDOW) revert BadRevealWindow();
        poolId = nextPoolId++;
        BlindPool storage p = pools[poolId];
        p.creator = msg.sender;
        p.commitment = commitment;
        p.createdAt = uint64(block.timestamp);
        p.revealDeadline = uint64(block.timestamp) + salesWindow;
        p.tier = uint8(tier);
        emit BlindPoolCreated(poolId, msg.sender, uint8(tier), commitment, p.revealDeadline);
    }

    /// @notice Buy a sealed blind pack from an open pool. Burns the pool tier's $SHRINK. Contents unknown until rip.
    /// @dev Sales stay closed until the curator calls `openSales`. Only slots already stocked can be sold
    ///      (packCount < slotCount), so no burn for an unbacked pack.
    function buyBlindPack(uint256 poolId) external nonReentrant returns (uint256 tokenId) {
        BlindPool storage p = _pool(poolId);
        if (p.closed) revert PoolClosed();
        if (!poolClose[poolId].salesOpen) revert SalesNotOpen();
        if (block.timestamp > p.revealDeadline) revert RevealExpired();
        if (p.packCount >= p.slotCount) revert PoolFull();
        if (p.packCount >= MAX_POOL_PACKS) revert PoolFull();

        uint256 burned = _burnShrink(burnFor(SealTier(p.tier)));
        tokenId = nextTokenId++;
        packIndexPlusOne[tokenId] = uint256(p.packCount) + 1;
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

    /// @notice Curator deposits one slot of contents. Slots must be stocked before `openSales` and before
    ///         the sales deadline, so buyers see a fixed prize set.
    function addBlindSlot(uint256 poolId, Item[] calldata items) external nonReentrant returns (uint256 slot) {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (p.closed) revert PoolClosed();
        if (poolClose[poolId].salesOpen) revert SalesStarted();
        if (block.timestamp > p.revealDeadline) revert RevealExpired();
        if (p.slotCount >= MAX_POOL_SLOTS) revert PoolFull();
        slot = p.slotCount;
        // effects before interactions (fix #15)
        p.slotCount += 1;
        _poolSlots[poolId].push();
        _deposit(items, maxItemsFor(SealTier(p.tier)), _poolSlots[poolId][slot], 0);
        if (p.closed) revert PoolClosed();
        emit BlindSlotAdded(poolId, slot, items.length);
    }

    /// @notice Curator freezes the slot set and opens pack sales. One-way: no further slots can be added.
    function openSales(uint256 poolId) external nonReentrant {
        BlindPool storage p = _pool(poolId);
        PoolClose storage c = poolClose[poolId];
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (p.closed) revert PoolClosed();
        if (c.salesOpen) revert SalesStarted();
        if (block.timestamp > p.revealDeadline) revert RevealExpired();
        if (p.slotCount == 0) revert PoolEmpty();
        c.salesOpen = true;
        emit BlindSalesOpened(poolId, p.slotCount);
    }

    /// @notice Close sales. Requires at least one slot per pack sold (surplus slots allowed).
    /// @dev The creator may close any time; after the sales deadline ANYONE may close, so buyers never
    ///      depend on the creator. Fixes the reveal entropy to a future block and gives the curator a
    ///      separate reveal window of REVEAL_GRACE after closing. Profile caching and streak registration
    ///      run in bounded chunks (`continueBlindPoolClose`) so every allowed pool size stays under the
    ///      Ink 16,777,216 per-transaction gas cap. Reveal is blocked until `closeComplete`.
    function closeBlindPool(uint256 poolId) external nonReentrant {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        if (p.closed) revert PoolClosed();
        if (msg.sender != p.creator && block.timestamp <= p.revealDeadline) revert NotPoolCreator();
        if (p.packCount == 0) revert PoolEmpty();
        if (p.slotCount < p.packCount) revert BadPool();
        p.closed = true;
        x.closedBlock = uint64(block.number);
        x.entropyBlock = uint64(block.number + ENTROPY_DELAY);
        x.revealDeadline2 = uint64(block.timestamp) + REVEAL_GRACE;
        PoolClose storage c = poolClose[poolId];
        c.walkAllEligible = true;
        c.walkAllBoost = true;
        emit BlindPoolClosed(poolId, p.packCount, x.entropyBlock, x.revealDeadline2);
        _continueClose(poolId);
    }

    /// @notice Permissionless: advance a closed pool's profile walk and pack registration by one bounded chunk.
    function continueBlindPoolClose(uint256 poolId) external nonReentrant {
        _continueClose(poolId);
    }

    function _continueClose(uint256 poolId) internal {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        PoolClose storage c = poolClose[poolId];
        if (!p.closed) revert PoolNotClosed();
        if (c.closeComplete) return;

        if (!x.profileCached) {
            IShrinkStreak sv = IShrinkStreak(streakVault);
            uint256 n = p.slotCount;
            uint256 i = c.profileCursor;
            uint256 end = i + MAX_PROFILE_SLOTS;
            if (end > n) end = n;
            while (i < end) {
                (bool e, bool b) = _profileOfItems(_poolSlots[poolId][i], sv);
                if (!e) c.walkAllEligible = false;
                if (!b) c.walkAllBoost = false;
                unchecked {
                    ++i;
                }
            }
            c.profileCursor = uint32(i);
            if (i == n) {
                bool required = sv.requireEligibleAsset();
                uint256 bps;
                if (n > 0 && c.walkAllEligible) bps = c.walkAllBoost ? 12_500 : 10_000;
                else bps = required ? 0 : 10_000;
                x.poolProfileBps = uint16(bps);
                x.profileCached = true;
            }
        }

        if (x.profileCached) {
            uint256[] storage packs = _poolPacks[poolId];
            uint256 n = packs.length;
            uint256 i = c.closeCursor;
            uint256 end = i + MAX_CLOSE_PACKS;
            if (end > n) end = n;
            if (end > i) {
                uint256[] memory batch = new uint256[](end - i);
                for (uint256 k; k < batch.length; ++k) {
                    batch[k] = packs[i + k];
                }
                IShrinkStreak(streakVault).onBlindPoolClosed(batch);
                c.closeCursor = uint32(end);
            }
            if (c.closeCursor == n) c.closeComplete = true;
        }

        emit BlindPoolCloseProgress(poolId, c.profileCursor, c.closeCursor, c.closeComplete);
    }

    /// @notice Pin the close-time entropy while its block hash is still retrievable (permissionless, optional).
    ///         Lets a late reveal use the pre-committed entropy even after block-hash history expires.
    function pinEntropy(uint256 poolId) external {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        if (!p.closed) revert PoolNotClosed();
        if (x.entropyPinned) return;
        if (block.number <= x.entropyBlock) revert EntropyNotReady();
        bytes32 h = _blockHash(x.entropyBlock);
        if (h == bytes32(0)) revert EntropyNotReady();
        x.pinnedEntropy = h;
        x.entropyPinned = true;
        emit EntropyPinned(poolId, h);
    }

    /// @notice Pin the armed fallback entropy while its block hash is still retrievable (permissionless).
    ///         Once pinned, a skipped finalize window cannot discard that draw.
    function pinFallbackEntropy(uint256 poolId) external {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        PoolClose storage c = poolClose[poolId];
        if (!p.closed) revert PoolNotClosed();
        if (p.revealed) revert AlreadyRevealed();
        if (!x.fallbackArmed) revert FallbackNotArmed();
        if (c.fallbackEntropyPinned) return;
        if (block.number <= x.fallbackEntropyBlock) revert EntropyNotReady();
        bytes32 h = _blockHash(x.fallbackEntropyBlock);
        if (h == bytes32(0)) revert EntropyNotReady();
        c.pinnedFallbackEntropy = h;
        c.fallbackEntropyPinned = true;
        emit FallbackEntropyPinned(poolId, h);
    }

    /// @notice Curator reveals the committed secret after closing and after the entropy block.
    /// @dev seed = keccak256(secret, poolId, hash(entropyBlock)) with entropyBlock fixed at close. If that hash
    ///      expires unpinned, the curator loses the reveal right (no re-roll); anyone may then use the fallback.
    function revealBlindPool(uint256 poolId, bytes32 secret) external nonReentrant {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (!p.closed) revert PoolNotClosed();
        if (!poolClose[poolId].closeComplete) revert CloseIncomplete();
        if (p.revealed) revert AlreadyRevealed();
        if (x.fallbackArmed) revert RevealExpired();
        if (block.timestamp > x.revealDeadline2) revert RevealExpired();
        if (keccak256(abi.encode(secret, p.creator)) != p.commitment) revert BadSecret();
        (bytes32 ent, bool ready) = _closeEntropy(poolId);
        if (!ready) revert EntropyExpired();
        p.seed = keccak256(abi.encode(secret, poolId, ent));
        p.revealed = true;
        emit BlindPoolRevealed(poolId, p.seed, false);
    }

    /// @notice If the curator never reveals, anyone can finalize after the curator reveal deadline.
    /// @dev Fix #3: two steps. (1) Arm: allowed after revealDeadline2; arming fixes a FUTURE block
    ///      fallbackEntropyBlock = block.number + FALLBACK_DELAY - 1 and ends the curator's reveal right.
    ///      (2) Finalize: once FALLBACK_DELAY blocks have passed (block.number > fallbackEntropyBlock),
    ///      seed = keccak256(hash(fallbackEntropyBlock), poolId, commitment, fallbackMix). The fallback never
    ///      reuses the close entropy, so the curator cannot compare two known seeds. Anyone may pin the armed
    ///      hash with `pinFallbackEntropy` while it is retrievable. If the hash expires unpinned, the skipped
    ///      block NUMBER is folded into fallbackMix (the hash itself is gone) and a new future block is armed
    ///      so the pool cannot stick. Reveal-or-abstain remains a curator trust assumption: only the curator
    ///      knows the secret, and surplus recovery is unchanged after a fallback.
    function finalizeBlindPoolFallback(uint256 poolId) external nonReentrant {
        BlindPool storage p = _pool(poolId);
        PoolExt storage x = poolExt[poolId];
        if (!p.closed) revert PoolNotClosed();
        if (!poolClose[poolId].closeComplete) revert CloseIncomplete();
        if (p.revealed) revert AlreadyRevealed();
        if (block.timestamp <= x.revealDeadline2) revert RevealNotExpired();

        if (!x.fallbackArmed) {
            x.fallbackArmed = true;
            x.fallbackArmBlock = uint64(block.number);
            x.fallbackEntropyBlock = uint64(block.number + FALLBACK_DELAY - 1);
            emit FallbackArmed(poolId, x.fallbackArmBlock, x.fallbackEntropyBlock);
            return;
        }
        if (block.number < uint256(x.fallbackArmBlock) + FALLBACK_DELAY) revert RevealNotExpired();
        if (block.number <= x.fallbackEntropyBlock) revert EntropyNotReady();

        // Fallback seed is taken only from the block fixed at arm time, never from the close entropy the
        // curator could already evaluate. Reveal-or-abstain is therefore not a choice between two known seeds.
        PoolClose storage c = poolClose[poolId];
        bytes32 ent;
        if (c.fallbackEntropyPinned) {
            ent = c.pinnedFallbackEntropy;
        } else {
            ent = _blockHash(x.fallbackEntropyBlock);
            if (ent != bytes32(0)) {
                c.pinnedFallbackEntropy = ent;
                c.fallbackEntropyPinned = true;
                emit FallbackEntropyPinned(poolId, ent);
            }
        }
        if (ent == bytes32(0)) {
            // Armed hash expired unpinned. The hash is no longer retrievable, so the block NUMBER is mixed
            // only as a skip marker; the next seed is an independent draw. Pinning during the history window
            // is what preserves a draw. Re-arm so the pool cannot stick.
            x.fallbackMix = keccak256(abi.encode(x.fallbackMix, x.fallbackEntropyBlock));
            x.fallbackArmBlock = uint64(block.number);
            x.fallbackEntropyBlock = uint64(block.number + FALLBACK_DELAY - 1);
            c.fallbackEntropyPinned = false;
            c.pinnedFallbackEntropy = bytes32(0);
            emit FallbackArmed(poolId, x.fallbackArmBlock, x.fallbackEntropyBlock);
            return;
        }
        p.seed = keccak256(abi.encode(ent, poolId, p.commitment, x.fallbackMix));
        p.revealed = true;
        emit BlindPoolRevealed(poolId, p.seed, true);
    }

    function _closeEntropy(uint256 poolId) internal returns (bytes32 ent, bool ready) {
        PoolExt storage x = poolExt[poolId];
        if (block.number <= x.entropyBlock) revert EntropyNotReady();
        if (x.entropyPinned) return (x.pinnedEntropy, true);
        ent = _blockHash(x.entropyBlock);
        if (ent != bytes32(0)) {
            x.pinnedEntropy = ent;
            x.entropyPinned = true;
            emit EntropyPinned(poolId, ent);
            return (ent, true);
        }
        // Expired unpinned: the curator does not get a second draw. Reveal right ends; fallback takes over.
        return (bytes32(0), false);
    }

    /// @dev blockhash within 256 blocks, else EIP-2935 history (up to ~8,191 blocks on Ink), else 0.
    function _blockHash(uint256 n) internal view returns (bytes32 h) {
        if (n >= block.number) return bytes32(0);
        if (block.number - n <= 256) return blockhash(n);
        (bool ok, bytes memory ret) = HISTORY_STORAGE.staticcall(abi.encode(n));
        if (ok && ret.length == 32) h = abi.decode(ret, (bytes32));
    }

    /// @notice Recover slots that no pack can receive. Pool creator only (assets go back to the creator who deposited).
    /// @dev Surplus exists when slotCount > packCount. If no pack was sold, every slot is surplus and recoverable by the
    ///      creator after the sales deadline. Otherwise only after the pool is revealed: slots at lazy-Fisher-Yates
    ///      positions >= packCount are exactly the slots no pack index maps to.
    function recoverSurplusSlots(uint256 poolId, uint256[] calldata positions) external nonReentrant {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (p.slotCount <= p.packCount) revert NothingSurplus();

        if (p.packCount == 0) {
            if (block.timestamp <= p.revealDeadline) revert SalesNotEnded();
            for (uint256 k; k < positions.length; ++k) {
                uint256 s = positions[k];
                if (s >= p.slotCount) revert BadIndex();
                _recoverSlot(poolId, s, p.creator);
            }
            return;
        }
        if (!p.revealed) revert NotRevealed();
        for (uint256 k; k < positions.length; ++k) {
            uint256 pos = positions[k];
            if (pos < p.packCount || pos >= p.slotCount) revert NotSurplusSlot();
            uint256 s = _fySlot(poolId, p, pos);
            _recoverSlot(poolId, s, p.creator);
        }
    }

    function _recoverSlot(uint256 poolId, uint256 s, address to) internal {
        if (surplusSlotRecovered[poolId][s]) revert AlreadyRecovered();
        Item[] storage items = _poolSlots[poolId][s];
        bool allDone = true;
        for (uint256 i; i < items.length; ++i) {
            if (surplusItemRecovered[poolId][s][i]) continue;
            if (_tryRelease(items[i], to)) {
                surplusItemRecovered[poolId][s][i] = true;
                emit SurplusItemRecovered(poolId, s, i, to);
            } else {
                allDone = false;
                emit SurplusItemRecoverFailed(poolId, s, i);
            }
        }
        if (allDone) {
            surplusSlotRecovered[poolId][s] = true;
            emit SurplusSlotRecovered(poolId, s, to);
        }
    }

    /// @notice Uncapped recovery of one surplus-slot item. Creator only. Reverts if the transfer fails.
    ///         `to` may be the creator or another address the creator chooses (e.g. if the creator cannot receive).
    function recoverSurplusItemFullGas(uint256 poolId, uint256 position, uint256 index, address to)
        external
        nonReentrant
    {
        BlindPool storage p = _pool(poolId);
        if (msg.sender != p.creator) revert NotPoolCreator();
        if (to == address(0) || to == address(this) || to == address(nft)) revert BadRecipient();
        address sv = streakVault;
        if (sv != address(0) && to == sv) revert BadRecipient();
        uint256 slot;
        if (p.packCount == 0) {
            if (block.timestamp <= p.revealDeadline) revert SalesNotEnded();
            if (position >= p.slotCount) revert BadIndex();
            slot = position;
        } else {
            if (!p.revealed) revert NotRevealed();
            if (position < p.packCount || position >= p.slotCount) revert NotSurplusSlot();
            slot = _fySlot(poolId, p, position);
        }
        if (surplusSlotRecovered[poolId][slot]) revert AlreadyRecovered();
        Item[] storage items = _poolSlots[poolId][slot];
        if (index >= items.length) revert BadIndex();
        if (surplusItemRecovered[poolId][slot][index]) return;
        _release(items[index], to);
        surplusItemRecovered[poolId][slot][index] = true;
        emit SurplusItemRecovered(poolId, slot, index, to);
        bool allDone = true;
        for (uint256 i; i < items.length; ++i) {
            if (!surplusItemRecovered[poolId][slot][i]) {
                allDone = false;
                break;
            }
        }
        if (allDone) {
            surplusSlotRecovered[poolId][slot] = true;
            emit SurplusSlotRecovered(poolId, slot, to);
        }
    }

    // ------------------------------------------------------------ direct-push ERC-721 staging

    /// @notice Return a directly pushed (staged) ERC-721 to the holder who pushed it, if they decide not to seal it.
    /// @dev Only the recorded depositor can withdraw. Uses the same safeTransferFrom release as _release; because
    ///      caller == from == address(this), ERC721-C Transfer Validator level 3 treats it as an owner transfer.
    function withdrawStagedERC721(address token, uint256 tokenId) external nonReentrant {
        if (stagedERC721Owner[token][tokenId] != msg.sender) revert NotStagedOwner();
        delete stagedERC721Owner[token][tokenId]; // CEI
        emit ERC721Unstaged(msg.sender, token, tokenId);
        _call(token, abi.encodeWithSelector(0x42842e0e, address(this), msg.sender, tokenId)); // safeTransferFrom
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x6352211e, tokenId));
        if (!ok || ret.length < 32 || abi.decode(ret, (address)) != msg.sender) revert TransferFailed();
    }

    // ------------------------------------------------------------ ripping

    /// @notice Rip the seal (one-call happy path). Only the current pack owner. Sends all contents to the owner and
    ///         leaves a torn-wrapper souvenir NFT. Reverts if any item cannot be delivered; use ripSealPartial then.
    function ripSeal(uint256 tokenId) external nonReentrant {
        _startRip(tokenId);
        Item[] storage items = _contents[tokenId];
        for (uint256 i; i < items.length; ++i) {
            _release(items[i], msg.sender);
            itemReleased[tokenId][i] = true;
            emit ItemReleased(tokenId, i, msg.sender);
        }
    }

    /// @notice Rip the seal even if some item's token is paused, blacklisting, malicious or otherwise failing.
    ///         Marks the pack ripped, assigns its blind slot, and delivers every item that can be delivered.
    ///         Items that fail stay in the vault, claimable ONLY by this ripper via releaseItems.
    function ripSealPartial(uint256 tokenId) external nonReentrant {
        _startRip(tokenId);
        Item[] storage items = _contents[tokenId];
        uint256 pending;
        for (uint256 i; i < items.length; ++i) {
            if (_tryRelease(items[i], msg.sender)) {
                itemReleased[tokenId][i] = true;
                emit ItemReleased(tokenId, i, msg.sender);
            } else {
                pending++;
                emit ItemReleaseFailed(tokenId, i);
            }
        }
        pendingItemCount[tokenId] = pending;
    }

    /// @notice Retry delivering pending items of a ripped pack. Only the address that ripped it (the ripper),
    ///         even if the souvenir NFT was sold afterwards. Delivers to the ripper. Uses the 400k gas cap.
    function releaseItems(uint256 tokenId, uint256[] calldata indexes) external nonReentrant {
        if (!seals[tokenId].isRipped) revert NotRipped();
        if (ripper[tokenId] != msg.sender) revert NotRipper();
        Item[] storage items = _contents[tokenId];
        for (uint256 k; k < indexes.length; ++k) {
            uint256 i = indexes[k];
            if (i >= items.length) revert BadIndex();
            if (itemReleased[tokenId][i]) continue;
            if (_tryRelease(items[i], msg.sender)) {
                itemReleased[tokenId][i] = true;
                pendingItemCount[tokenId] -= 1;
                emit ItemReleased(tokenId, i, msg.sender);
            } else {
                emit ItemReleaseFailed(tokenId, i);
            }
        }
    }

    /// @notice Uncapped retry of one pending item. Ripper only. Forwards all remaining gas and reverts on failure.
    ///         `to` may be the ripper or another address the ripper chooses (e.g. if the ripper cannot receive).
    function releaseItemFullGas(uint256 tokenId, uint256 index, address to) external nonReentrant {
        if (!seals[tokenId].isRipped) revert NotRipped();
        if (ripper[tokenId] != msg.sender) revert NotRipper();
        if (to == address(0) || to == address(this) || to == address(nft)) revert BadRecipient();
        address sv = streakVault;
        if (sv != address(0) && to == sv) revert BadRecipient();
        Item[] storage items = _contents[tokenId];
        if (index >= items.length) revert BadIndex();
        if (itemReleased[tokenId][index]) return;
        _release(items[index], to);
        itemReleased[tokenId][index] = true;
        pendingItemCount[tokenId] -= 1;
        emit ItemReleased(tokenId, index, to);
    }

    function _startRip(uint256 tokenId) internal {
        if (nft.ownerOf(tokenId) != msg.sender) revert NotOwner();
        PackSeal storage s = seals[tokenId];
        if (s.isRipped) revert AlreadyRipped();

        // Effects
        s.isRipped = true;
        s.rippedAtBlock = uint64(block.number);
        s.rippedAtTimestamp = uint64(block.timestamp);
        ripper[tokenId] = msg.sender;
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
        nft.notifyRipped(tokenId);
        emit SealRipped(tokenId, msg.sender, s.rippedAtBlock, fw, slot);
    }

    /// @dev Fix #5: binds the slot to the pack's own index in its pool through a seed-keyed lazy Fisher-Yates
    ///      permutation, evaluated in index order and cached. Rip order cannot change a pack's slot.
    function _assignBlindSlot(uint256 tokenId) internal returns (uint256 slot) {
        uint256 poolId = packPool[tokenId];
        BlindPool storage p = pools[poolId];
        if (!p.revealed) revert NotRevealed();
        uint256 idx = packIndexPlusOne[tokenId] - 1;
        slot = _fySlot(poolId, p, idx);
        p.assignedCount += 1;
        packSlotPlusOne[tokenId] = slot + 1;
        emit BlindSlotBound(poolId, tokenId, idx, slot);
    }

    /// @notice Permissionless: advance a revealed pool's lazy Fisher-Yates table by up to `maxSteps`
    ///         (capped at MAX_SHUFFLE_STEPS) so a later high-index rip stays under the Ink per-tx gas cap.
    function advanceShuffle(uint256 poolId, uint256 maxSteps) external nonReentrant returns (uint256 progress) {
        BlindPool storage p = _pool(poolId);
        if (!p.revealed) revert NotRevealed();
        if (maxSteps == 0 || maxSteps > MAX_SHUFFLE_STEPS) maxSteps = MAX_SHUFFLE_STEPS;
        progress = _advanceFy(poolId, p, _fyProgress[poolId] + maxSteps);
        emit ShuffleAdvanced(poolId, progress);
    }

    function fyProgress(uint256 poolId) external view returns (uint256) {
        return _fyProgress[poolId];
    }

    /// @dev Permutation value at position pos. Reverts ShuffleNotReady if more than MAX_SHUFFLE_STEPS
    ///      unevaluated positions remain, so a high-index rip cannot exceed the per-tx gas cap.
    function _fySlot(uint256 poolId, BlindPool storage p, uint256 pos) internal returns (uint256) {
        uint256 i = _fyProgress[poolId];
        if (pos >= i && pos - i + 1 > MAX_SHUFFLE_STEPS) revert ShuffleNotReady();
        _advanceFy(poolId, p, pos + 1);
        uint256 v = _fy[poolId][pos];
        return v == 0 ? pos : v - 1;
    }

    /// @dev Advance the lazy Fisher-Yates table until progress >= end (or slotCount).
    function _advanceFy(uint256 poolId, BlindPool storage p, uint256 end) internal returns (uint256 i) {
        uint256 n = p.slotCount;
        if (end > n) end = n;
        mapping(uint256 => uint256) storage fy = _fy[poolId];
        i = _fyProgress[poolId];
        while (i < end) {
            uint256 j = i + (uint256(keccak256(abi.encode(p.seed, poolId, i))) % (n - i));
            uint256 vi = fy[i] == 0 ? i : fy[i] - 1;
            uint256 vj = fy[j] == 0 ? j : fy[j] - 1;
            fy[i] = vj + 1;
            fy[j] = vi + 1;
            unchecked {
                ++i;
            }
        }
        if (i > _fyProgress[poolId]) _fyProgress[poolId] = uint32(i);
    }

    mapping(uint256 => uint32) private _fyProgress;

    function slotAssigned(uint256 poolId, uint256 slot) external view returns (bool) {
        // kept for compatibility: true if some ripped pack received this slot
        uint256[] storage packs = _poolPacks[poolId];
        for (uint256 i; i < packs.length; ++i) {
            if (packSlotPlusOne[packs[i]] == slot + 1) return true;
        }
        return false;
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
                if (stagedERC721Owner[it.token][it.id] == msg.sender) {
                    // Direct-push path: the holder already pushed this NFT in (ERC721-C friendly). Consume the
                    // staging record so it can never be sealed twice or withdrawn afterwards.
                    delete stagedERC721Owner[it.token][it.id];
                    (bool okS, bytes memory retS) = it.token.staticcall(abi.encodeWithSelector(0x6352211e, it.id));
                    if (!okS || retS.length < 32 || abi.decode(retS, (address)) != address(this)) {
                        revert StagedAssetMissing();
                    }
                    emit ERC721Unstaged(msg.sender, it.token, it.id);
                } else {
                    // Before-pull ownership check: a non-standard ERC-721 that ignores `from` must not
                    // re-seal an NFT the vault already holds.
                    (bool okBefore, bytes memory retBefore) =
                        it.token.staticcall(abi.encodeWithSelector(0x6352211e, it.id));
                    if (!okBefore || retBefore.length < 32 || abi.decode(retBefore, (address)) != msg.sender) {
                        revert BadItem();
                    }
                    _pullToken = it.token;
                    _pullTokenId = it.id;
                    _call(it.token, abi.encodeWithSelector(0x42842e0e, msg.sender, address(this), it.id)); // safeTransferFrom
                    _pullToken = address(0);
                    _pullTokenId = 0;
                    // verify the NFT actually arrived
                    (bool ok, bytes memory ret) = it.token.staticcall(abi.encodeWithSelector(0x6352211e, it.id));
                    if (!ok || ret.length < 32 || abi.decode(ret, (address)) != address(this)) revert BadItem();
                }
                received = 1;
            } else if (it.kind == AssetKind.ERC1155) {
                if (it.amount == 0) revert BadItem();
                uint256 before1155 = _balance1155(it.token, it.id);
                _call(
                    it.token,
                    abi.encodeWithSelector(0xf242432a, msg.sender, address(this), it.id, it.amount, bytes(""))
                );
                // fix #13: verify arrival by balance delta
                received = _balance1155(it.token, it.id) - before1155;
                if (received < it.amount) revert BadItem();
            } else {
                if (it.amount == 0) revert BadItem();
                // fix #12: reject ERC-721 contracts passed as ERC-20 (shared transferFrom selector)
                if (_supportsERC721(it.token)) revert BadItem();
                uint256 before = _balance(it.token, address(this));
                _safeTransferFrom(it.token, msg.sender, address(this), it.amount);
                received = _balance(it.token, address(this)) - before;
                if (received == 0 || received > it.amount) revert BadItem();
                // Non-ERC-165 ERC-721 passed as ERC-20: transferFrom moves token id == amount.
                (bool okOwner, bytes memory retOwner) =
                    it.token.staticcall(abi.encodeWithSelector(0x6352211e, it.amount));
                if (okOwner && retOwner.length >= 32 && abi.decode(retOwner, (address)) == address(this)) {
                    revert BadItem();
                }
            }
            dst.push(Item({kind: it.kind, token: it.token, id: it.id, amount: received}));
            emit ItemWrapped(tokenId, uint8(it.kind), it.token, it.id, received);
        }
    }

    function _supportsERC721(address token) internal view returns (bool) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x01ffc9a7, bytes4(0x80ac58cd)));
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 1;
    }

    function _balance1155(address token, uint256 id) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x00fdd58e, address(this), id));
        if (!ok || ret.length < 32) revert TransferFailed();
        return abi.decode(ret, (uint256));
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

    /// @dev Gas-limited release attempt that never bubbles a revert. Returns false if the item was not delivered.
    ///      Reverts InsufficientGas if the caller did not supply enough gas to forward the full 400k allowance
    ///      (63/64 rule), so a starved transfer is never recorded as a token refusal.
    function _tryRelease(Item storage it, address to) internal returns (bool) {
        uint256 minGas = (RELEASE_GAS_LIMIT * 64) / 63 + 50_000;
        if (gasleft() < minGas) revert InsufficientGas();
        bytes memory data;
        if (it.kind == AssetKind.ERC20) {
            data = abi.encodeWithSelector(0xa9059cbb, to, it.amount);
        } else if (it.kind == AssetKind.ERC721) {
            data = abi.encodeWithSelector(0x42842e0e, address(this), to, it.id);
        } else {
            data = abi.encodeWithSelector(0xf242432a, address(this), to, it.id, it.amount, bytes(""));
        }
        // Copy at most one return word so a malicious token cannot return-bomb the rip.
        bool ok;
        uint256 retSize;
        uint256 word;
        uint256 gasLimit = RELEASE_GAS_LIMIT;
        address token = it.token;
        assembly {
            ok := call(gasLimit, token, 0, add(data, 32), mload(data), 0, 0)
            retSize := returndatasize()
            if iszero(lt(retSize, 32)) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        if (!ok) {
            // If the sub-call burned the forwarded stipend, remaining gas is ~1/64 of what we had; treat as
            // starvation rather than a token refusal when the caller clearly undershot.
            if (gasleft() < RELEASE_GAS_LIMIT / 63) revert InsufficientGas();
            return false;
        }
        if (it.kind == AssetKind.ERC20) return retSize == 0 || (retSize >= 32 && word == 1);
        return true;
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

    /// @notice ERC-721 receiver. Accepts the vault's own pulls (_deposit) and direct holder pushes, which are staged.
    /// @dev Direct push: the holder calls token.safeTransferFrom(holder, vault, id), so operator == from == holder and
    ///      ERC721-C Transfer Validator level 3 allows it without allowlisting this vault. Third-party operator pushes
    ///      and mints straight to the vault are rejected. Staged NFTs are claimed by the depositor via sealPack /
    ///      addBlindSlot, or returned with withdrawStagedERC721. A plain transferFrom (no receiver callback) is NOT
    ///      staged and cannot be recovered, so holders must use safeTransferFrom.
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata) external returns (bytes4) {
        if (msg.sender == address(nft)) revert BadItem();
        if (_pullToken != address(0) && msg.sender == _pullToken && tokenId == _pullTokenId) return 0x150b7a02;
        if (from == address(0) || operator != from) revert DirectPushOnly();
        if (stagedERC721Owner[msg.sender][tokenId] != address(0)) revert AlreadyStaged();
        stagedERC721Owner[msg.sender][tokenId] = from;
        emit ERC721Staged(from, msg.sender, tokenId);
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
