// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPackVaultNFT {
    function nft() external view returns (address);
}

interface ISealNFTOwner {
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IPackProfile {
    /// @dev 0 = not streak-eligible, 10_000 = eligible (1x), 12_500 = QUOTRONS ecosystem boost (1.25x).
    function streakProfileBps(uint256 tokenId) external view returns (uint256);
    function isBlindPack(uint256 tokenId) external view returns (bool);
}

/// @title ShrinkStreakVault
/// @notice Mint-in-Box Sealed Streak reward vault for Shrink Wrapped on Ink L2 (57073). Rewards are native ETH only
///         (never xStocks or any other asset).
///         weight = tierBase x (1 + 2 x min(daysSealed, 90) / 90) x profile; tierBase 1.0 / 1.5 / 2.0;
///         profile 0 (ineligible) / 1.0 (eligible) / 1.25 (Hardwired QUOTRON sealed together with Templars or PRTSCN).
/// @dev Epoch accumulator. Time is split into 1-day epochs. Funding received during an epoch is credited to that
///      epoch. When an epoch closes, its reward-per-weight = epochRewards / totalWeight(epoch end) is stored.
///      A pack earns an epoch only if the epoch ends strictly after it was sealed and strictly before it was ripped:
///      a pack ripped mid-epoch forfeits that (still open) epoch, whose divisor no longer contains it.
///      Claiming never touches the seal.
///      Total weight is tracked with running sums: uncapped packs contribute base x (1 + 2 (t - sealedAt) / CAP),
///      capped packs contribute 3 x base. Packs move to the capped group at the first epoch end >= sealedAt + 90 days.
///
///      QUOTRONS ecosystem allowlist: `allowlistCurator` may ONLY add/remove eligible Ink collections. It has no
///      custody, pause, upgrade or withdrawal power of any kind, and cannot touch ETH or packed assets. Sealing stays
///      permissionless: any Ink ERC-721/1155/20 can be vacuum-sealed; the allowlist only decides streak eligibility.
///      The pack vault is the only contract that registers seals/rips; only its NFT reports transfers.
contract ShrinkStreakVault {
    uint256 public constant WAD = 1e18;
    uint256 public constant EPOCH = 1 days;
    uint256 public constant CAP = 90 days;
    uint256 internal constant P = 1e36;
    uint256 public constant MAX_STEPS = 400;
    uint256 public constant PROFILE_NONE = 0;
    uint256 public constant PROFILE_ELIGIBLE = 10_000;
    uint256 public constant PROFILE_BOOST = 12_500;

    address public immutable packVault;
    address public immutable sealNFT;
    uint256 public immutable startTime;
    /// @notice May only curate the eligible-collection allowlist (no custody powers).
    address public immutable allowlistCurator;
    /// @notice If true, a pack earns ETH streak rewards only if it holds >= 1 asset from an eligible Ink collection.
    bool public immutable requireEligibleAsset;

    struct Pack {
        uint64 sealedAt;
        uint64 rippedAt;
        uint64 nextEpoch; // next epoch to settle for this pack
        uint8 tier;
        bool registered;
        bool ripped;
        bool weighted; // currently counted in the running totals
        bool profileLocked; // blind packs lock their profile when their pool closes
        uint16 profileBps;
        uint256 accrued;
    }

    struct Bucket {
        uint256 base;
        uint256 baseTime;
    }

    mapping(uint256 => Pack) public packs;
    mapping(address => uint256) public credit;
    mapping(address => bool) public eligibleCollection;

    // running sums
    uint256 public uncBase;
    uint256 public uncBaseTime;
    uint256 public capBase;
    /// @dev maturity bucket -> sums. Keyed by the first epoch end at which a pack is fully capped (>= sealedAt + CAP),
    ///      so totals and per-pack weights switch to 3x at exactly the same moment.
    mapping(uint256 => Bucket) public maturityBucket;
    uint256 public syncedMaturityKey; // epoch-end key up to which maturity has been processed

    // epochs
    uint256 public closedEpochs; // number of epochs closed so far
    mapping(uint256 => uint256) public epochRewards;
    mapping(uint256 => uint256) public epochRPW; // scaled by P
    uint256 public carry;
    uint256 public totalFunded;
    uint256 public totalClaimed;
    /// @notice Cumulative rewards settled into pack `accrued` balances. Never decremented on payout; unpaid
    ///         remainder is `totalAllocated - totalClaimed` only after every pack has been settled. Unsettled
    ///         closed-epoch rewards are not included. Solvency is `address(this).balance` covering live claims.
    uint256 public totalAllocated;

    uint256 private _lock = 1;

    event RewardsFunded(address indexed from, uint256 amount);
    event PackRegistered(uint256 indexed tokenId, uint8 tier, uint256 sealedAt);
    event PackRipped(uint256 indexed tokenId, uint256 finalWeight);
    event PackTransferSettled(uint256 indexed tokenId, address indexed from, uint256 amount);
    event PackProfileSet(uint256 indexed tokenId, uint256 profileBps);
    event Claimed(uint256 indexed tokenId, address indexed to, uint256 amount);
    event CreditWithdrawn(address indexed to, uint256 amount);
    event EligibleCollectionSet(address indexed collection, bool eligible);

    error NotPackVault();
    error NotSealNFT();
    error NotAllowlistCurator();
    error Reentrant();
    error NotOwner();
    error UnknownPack();
    error NothingToClaim();
    error EthTransferFailed();
    error NoEth();
    error NotSynced();
    error ZeroAddress();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(
        address packVault_,
        address allowlistCurator_,
        bool requireEligibleAsset_,
        address[] memory initialEligibleCollections
    ) {
        packVault = packVault_;
        sealNFT = IPackVaultNFT(packVault_).nft();
        startTime = block.timestamp;
        syncedMaturityKey = _maturityKey(block.timestamp);
        allowlistCurator = allowlistCurator_;
        requireEligibleAsset = requireEligibleAsset_;
        for (uint256 i; i < initialEligibleCollections.length; ++i) {
            address c = initialEligibleCollections[i];
            if (c == address(0)) revert ZeroAddress();
            eligibleCollection[c] = true;
            emit EligibleCollectionSet(c, true);
        }
    }

    receive() external payable {
        _fund();
    }

    function fundRewards() external payable {
        _fund();
    }

    function _fund() internal {
        if (msg.value == 0) revert NoEth();
        _close();
        epochRewards[_epochOf(block.timestamp)] += msg.value;
        totalFunded += msg.value;
        emit RewardsFunded(msg.sender, msg.value);
    }

    /// @notice Close ended epochs (at most MAX_STEPS per call; call again if far behind).
    function sync() external {
        _close();
    }

    /// @notice True once every ended epoch has been closed and maturity processed up to now.
    function isSynced() public view returns (bool) {
        return closedEpochs == _epochOf(block.timestamp) && syncedMaturityKey >= _maturityKey(block.timestamp);
    }

    // ---------------------------------------------------------------- allowlist (no custody powers)

    /// @notice Add or remove an Ink collection from the streak-eligibility allowlist. Allowlist curator only.
    /// @dev Affects packs sealed after the change (and blind packs whose pool closes after it). Cannot move funds.
    function setEligibleCollection(address collection, bool eligible) external {
        if (msg.sender != allowlistCurator) revert NotAllowlistCurator();
        if (collection == address(0)) revert ZeroAddress();
        eligibleCollection[collection] = eligible;
        emit EligibleCollectionSet(collection, eligible);
    }

    // ---------------------------------------------------------------- weights

    function tierBase(uint8 tier) public pure returns (uint256) {
        if (tier == 0) return 1e18;
        if (tier == 1) return 1.5e18;
        return 2e18;
    }

    function streakMultiplier(uint256 sealedSeconds) public pure returns (uint256) {
        uint256 e = sealedSeconds > CAP ? CAP : sealedSeconds;
        return WAD + (2 * WAD * e) / CAP;
    }

    /// @notice Effective base weight of a pack (tier base x profile). 0 if the pack earns no streak rewards.
    function effectiveBase(uint256 tokenId) public view returns (uint256) {
        Pack storage p = packs[tokenId];
        return (tierBase(p.tier) * p.profileBps) / PROFILE_ELIGIBLE;
    }

    function weightAt(uint256 tokenId, uint256 timestamp) public view returns (uint256) {
        Pack storage p = packs[tokenId];
        if (!p.registered) return 0;
        return _packWeight(p, timestamp);
    }

    function currentWeight(uint256 tokenId) external view returns (uint256) {
        return weightAt(tokenId, block.timestamp);
    }

    function _base(Pack storage p) internal view returns (uint256) {
        return (tierBase(p.tier) * p.profileBps) / PROFILE_ELIGIBLE;
    }

    function _packWeight(Pack storage p, uint256 t) internal view returns (uint256) {
        if (p.ripped && p.rippedAt < t) t = p.rippedAt;
        uint256 base = _base(p);
        if (t <= p.sealedAt) return base;
        return (base * streakMultiplier(t - p.sealedAt)) / WAD;
    }

    function _epochOf(uint256 t) internal view returns (uint256) {
        return (t - startTime) / EPOCH;
    }

    function _epochStart(uint256 e) internal view returns (uint256) {
        return startTime + e * EPOCH;
    }

    function _epochEnd(uint256 e) internal view returns (uint256) {
        return startTime + (e + 1) * EPOCH;
    }

    /// @dev Key (epoch end) of the first epoch close at which a pack sealed at t is fully capped.
    function _maturityKeyForSeal(uint256 t) internal view returns (uint256) {
        uint256 e = _epochOf(t + CAP);
        uint256 end = _epochEnd(e);
        if (end < t + CAP) end += EPOCH;
        return end;
    }

    function _maturityKey(uint256 t) internal view returns (uint256) {
        if (t < startTime) return startTime;
        return startTime + _epochOf(t) * EPOCH;
    }

    /// @notice Total weight of active packs at time t, from the running sums. Exact only if maturity has been
    ///         processed up to t.
    function totalWeightAt(uint256 t) public view returns (uint256) {
        uint256 growth;
        if (uncBase > 0 && t * uncBase > uncBaseTime) {
            growth = (2 * (t * uncBase - uncBaseTime)) / CAP;
        }
        return 3 * capBase + uncBase + growth;
    }

    function totalWeightNow() external view returns (uint256) {
        return totalWeightAt(block.timestamp);
    }

    // ---------------------------------------------------------------- closing epochs

    /// @dev Mature every bucket whose key is in (syncedMaturityKey, key].
    function _matureThrough(uint256 key) internal {
        uint256 d = syncedMaturityKey;
        uint256 steps;
        while (d < key && steps < MAX_STEPS) {
            d += EPOCH;
            steps++;
            Bucket storage b = maturityBucket[d];
            if (b.base != 0) {
                uncBase -= b.base;
                uncBaseTime -= b.baseTime;
                capBase += b.base;
                delete maturityBucket[d];
            }
        }
        syncedMaturityKey = d;
    }

    /// @dev Close every epoch whose end is <= now.
    function _close() internal {
        uint256 target = _epochOf(block.timestamp); // epochs [0, target) have ended
        uint256 e = closedEpochs;
        uint256 steps;
        while (e < target && steps < MAX_STEPS) {
            uint256 end = _epochEnd(e);
            _matureThrough(end);
            uint256 w = totalWeightAt(end);
            uint256 r = epochRewards[e] + carry;
            carry = 0;
            if (w == 0) {
                carry = r;
                epochRPW[e] = 0;
            } else {
                epochRPW[e] = (r * P) / w;
            }
            e++;
            steps++;
        }
        closedEpochs = e;
        if (e == target) _matureThrough(_maturityKey(block.timestamp));
    }

    /// @dev Fix #17: never change the totals while old epochs are still unclosed.
    function _closeAll() internal {
        _close();
        if (closedEpochs != _epochOf(block.timestamp) || syncedMaturityKey < _maturityKey(block.timestamp)) {
            revert NotSynced();
        }
    }

    // ---------------------------------------------------------------- settlement

    /// @dev Accrue closed epochs for a pack. Stops at MAX_STEPS; remainder settles on the next call.
    ///      Fix #1: a ripped pack earns no epoch that ends after it was ripped.
    function _settle(uint256 tokenId) internal {
        Pack storage p = packs[tokenId];
        uint256 e = p.nextEpoch;
        uint256 limit = closedEpochs;
        uint256 add;
        uint256 steps;
        bool done;
        while (e < limit && steps < MAX_STEPS) {
            if (p.ripped && _epochEnd(e) > p.rippedAt) {
                done = true;
                break;
            }
            uint256 end = _epochEnd(e);
            if (end > p.sealedAt) {
                uint256 rpw = epochRPW[e];
                if (rpw != 0) add += (rpw * _packWeight(p, end)) / P;
            }
            e++;
            steps++;
        }
        if (done || (p.ripped && e == limit && _epochEnd(e) > p.rippedAt)) {
            // skip every remaining epoch; nothing more can accrue
            if (limit > e) e = limit;
        }
        p.nextEpoch = uint64(e);
        if (add > 0) {
            p.accrued += add;
            totalAllocated += add;
        }
    }

    function _pendingExtra(uint256 tokenId) internal view returns (uint256 add) {
        Pack storage p = packs[tokenId];
        uint256 e = p.nextEpoch;
        uint256 limit = closedEpochs;
        while (e < limit) {
            if (p.ripped && _epochEnd(e) > p.rippedAt) break;
            uint256 end = _epochEnd(e);
            if (end > p.sealedAt) {
                uint256 rpw = epochRPW[e];
                if (rpw != 0) add += (rpw * _packWeight(p, end)) / P;
            }
            e++;
        }
    }

    // ---------------------------------------------------------------- totals membership

    function _addToTotals(Pack storage p) internal {
        uint256 base = _base(p);
        p.weighted = true;
        if (base == 0) return;
        uint256 key = _maturityKeyForSeal(p.sealedAt);
        if (syncedMaturityKey >= key) {
            capBase += base;
        } else {
            uncBase += base;
            uncBaseTime += base * p.sealedAt;
            Bucket storage b = maturityBucket[key];
            b.base += base;
            b.baseTime += base * p.sealedAt;
        }
    }

    function _removeFromTotals(Pack storage p) internal {
        if (!p.weighted) return;
        p.weighted = false;
        uint256 base = _base(p);
        if (base == 0) return;
        uint256 key = _maturityKeyForSeal(p.sealedAt);
        if (syncedMaturityKey >= key) {
            capBase -= base;
        } else {
            uncBase -= base;
            uncBaseTime -= base * p.sealedAt;
            Bucket storage b = maturityBucket[key];
            b.base -= base;
            b.baseTime -= base * p.sealedAt;
        }
    }

    function _profile(uint256 tokenId) internal view returns (uint16) {
        uint256 bps = IPackProfile(packVault).streakProfileBps(tokenId);
        if (bps != PROFILE_NONE && bps != PROFILE_ELIGIBLE && bps != PROFILE_BOOST) bps = PROFILE_ELIGIBLE;
        return uint16(bps);
    }

    // ---------------------------------------------------------------- hooks

    function onSeal(uint256 tokenId, uint8 tier) external {
        if (msg.sender != packVault) revert NotPackVault();
        _closeAll();
        Pack storage p = packs[tokenId];
        p.sealedAt = uint64(block.timestamp);
        p.tier = tier;
        p.registered = true;
        p.nextEpoch = uint64(_epochOf(block.timestamp));
        bool blind = IPackProfile(packVault).isBlindPack(tokenId);
        // Blind packs: contents unknown until the pool closes, so no weight until then.
        p.profileBps = blind ? 0 : _profile(tokenId);
        p.profileLocked = !blind;
        _addToTotals(p);
        emit PackRegistered(tokenId, tier, block.timestamp);
        emit PackProfileSet(tokenId, p.profileBps);
    }

    /// @notice Called by the pack vault when a blind pool closes (contents fixed): lock each pack's profile.
    /// @dev Blind packs are registered with profile 0, so `_settle` cannot accrue anything for epochs before
    ///      this call. Skipping that walk keeps registration O(1) per pack no matter how many epochs passed
    ///      since purchase. `nextEpoch` is set to `closedEpochs` BEFORE the real profile is written, so a
    ///      pack first earns in the epoch it is registered and the vault stays solvent. The pack vault
    ///      registers packs in bounded batches; a pack registered after later epochs have closed skips those
    ///      epochs too, because their divisors did not include it.
    function onBlindPoolClosed(uint256[] calldata tokenIds) external {
        if (msg.sender != packVault) revert NotPackVault();
        _closeAll();
        for (uint256 i; i < tokenIds.length; ++i) {
            Pack storage p = packs[tokenIds[i]];
            if (!p.registered || p.profileLocked) continue;
            p.nextEpoch = uint64(closedEpochs);
            if (!p.ripped) _removeFromTotals(p);
            p.profileBps = _profile(tokenIds[i]);
            p.profileLocked = true;
            if (!p.ripped) _addToTotals(p);
            emit PackProfileSet(tokenIds[i], p.profileBps);
        }
    }

    function onRip(uint256 tokenId) external returns (uint256 finalWeight) {
        if (msg.sender != packVault) revert NotPackVault();
        _closeAll();
        Pack storage p = packs[tokenId];
        if (!p.registered) revert UnknownPack();
        _settle(tokenId);
        finalWeight = _packWeight(p, block.timestamp);
        _removeFromTotals(p);
        p.ripped = true;
        p.rippedAt = uint64(block.timestamp);
        emit PackRipped(tokenId, finalWeight);
    }

    /// @dev Fix #8: settle rewards to the seller for sealed AND ripped (souvenir) packs.
    function onPackTransfer(uint256 tokenId, address from, address) external {
        if (msg.sender != sealNFT) revert NotSealNFT();
        Pack storage p = packs[tokenId];
        if (!p.registered) return;
        _closeAll();
        // Settle every closed epoch earned while `from` held the pack.
        while (p.nextEpoch < closedEpochs) {
            uint64 before = p.nextEpoch;
            _settle(tokenId);
            if (p.nextEpoch == before) break;
        }
        uint256 amt = p.accrued;
        if (amt > 0) {
            p.accrued = 0;
            credit[from] += amt;
        }
        emit PackTransferSettled(tokenId, from, amt);
    }

    /// @notice Permissionless: advance a pack's settlement by up to MAX_STEPS closed epochs.
    function settle(uint256 tokenId) external returns (uint64 nextEpoch) {
        Pack storage p = packs[tokenId];
        if (!p.registered) revert UnknownPack();
        _close();
        _settle(tokenId);
        return p.nextEpoch;
    }

    // ---------------------------------------------------------------- claims

    function pendingRewards(uint256 tokenId) external view returns (uint256) {
        Pack storage p = packs[tokenId];
        if (!p.registered) return 0;
        return p.accrued + _pendingExtra(tokenId);
    }

    /// @notice Claim a pack's streak rewards. Only the current seal/souvenir owner. Never touches packed assets.
    function claim(uint256 tokenId) external nonReentrant returns (uint256 amount) {
        if (ISealNFTOwner(sealNFT).ownerOf(tokenId) != msg.sender) revert NotOwner();
        _close();
        Pack storage p = packs[tokenId];
        if (!p.registered) revert UnknownPack();
        _settle(tokenId);
        amount = p.accrued;
        if (amount == 0) {
            // Persist progress through leading zero-reward epochs so later rewards stay reachable.
            if (p.nextEpoch < closedEpochs) return 0;
            revert NothingToClaim();
        }
        p.accrued = 0;
        totalClaimed += amount;
        _send(msg.sender, amount);
        emit Claimed(tokenId, msg.sender, amount);
    }

    /// @notice Withdraw rewards settled to you when packs you held were sold.
    function withdrawCredit() external nonReentrant returns (uint256 amount) {
        amount = credit[msg.sender];
        if (amount == 0) revert NothingToClaim();
        credit[msg.sender] = 0;
        totalClaimed += amount;
        _send(msg.sender, amount);
        emit CreditWithdrawn(msg.sender, amount);
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }
}
