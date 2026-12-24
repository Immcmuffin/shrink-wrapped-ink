// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPackVaultNFT {
    function nft() external view returns (address);
}

interface ISealNFTOwner {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/// @title ShrinkStreakVault
/// @notice Mint-in-Box Sealed Streak reward vault for Shrink Wrapped on Ink L2 (57073). Rewards are native ETH.
///         weight = tierBase x (1 + 2 x min(daysSealed, 90) / 90); tierBase 1.0 / 1.5 / 2.0.
/// @dev Epoch accumulator. Time is split into 1-day epochs. Funding received during an epoch is credited to that
///      epoch. When an epoch closes, its reward-per-weight = epochRewards / totalWeight(epoch end) is stored.
///      A pack's reward for an epoch = its weight at the epoch end x reward-per-weight, for every epoch that ends
///      after it was sealed and starts before it was ripped. Claiming never touches the seal.
///      Total weight is tracked with running sums: uncapped packs contribute base x (1 + 2 (t - sealedAt) / CAP),
///      capped packs contribute 3 x base. Packs move to the capped group through maturity buckets keyed by seal day.
///      Adminless: only the immutable pack vault registers seals/rips; only its NFT reports transfers.
contract ShrinkStreakVault {
    uint256 public constant WAD = 1e18;
    uint256 public constant EPOCH = 1 days;
    uint256 public constant CAP = 90 days;
    uint256 internal constant P = 1e36;
    uint256 public constant MAX_STEPS = 400;

    address public immutable packVault;
    address public immutable sealNFT;
    uint256 public immutable startTime;

    struct Pack {
        uint64 sealedAt;
        uint64 rippedAt;
        uint64 nextEpoch; // next epoch to settle for this pack
        uint8 tier;
        bool registered;
        bool ripped;
        uint256 accrued;
    }

    struct Bucket {
        uint256 base;
        uint256 baseTime;
    }

    mapping(uint256 => Pack) public packs;
    mapping(address => uint256) public credit;

    // running sums
    uint256 public uncBase;
    uint256 public uncBaseTime;
    uint256 public capBase;
    mapping(uint256 => Bucket) public maturityBucket; // seal day -> sums; matures 90 days after seal day
    uint256 public syncedDay; // absolute day index up to which maturity has been processed

    // epochs
    uint256 public closedEpochs; // number of epochs closed so far
    mapping(uint256 => uint256) public epochRewards;
    mapping(uint256 => uint256) public epochRPW; // scaled by P
    uint256 public carry;
    uint256 public totalFunded;
    uint256 public totalClaimed;

    uint256 private _lock = 1;

    event RewardsFunded(address indexed from, uint256 amount);
    event PackRegistered(uint256 indexed tokenId, uint8 tier, uint256 sealedAt);
    event PackRipped(uint256 indexed tokenId, uint256 finalWeight);
    event PackTransferSettled(uint256 indexed tokenId, address indexed from, uint256 amount);
    event Claimed(uint256 indexed tokenId, address indexed to, uint256 amount);
    event CreditWithdrawn(address indexed to, uint256 amount);

    error NotPackVault();
    error NotSealNFT();
    error Reentrant();
    error NotOwner();
    error UnknownPack();
    error NothingToClaim();
    error EthTransferFailed();
    error NoEth();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address packVault_) {
        packVault = packVault_;
        sealNFT = IPackVaultNFT(packVault_).nft();
        startTime = block.timestamp;
        syncedDay = block.timestamp / 1 days;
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

    function sync() external {
        _close();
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

    function weightAt(uint256 tokenId, uint256 timestamp) public view returns (uint256) {
        Pack storage p = packs[tokenId];
        if (!p.registered) return 0;
        return _packWeight(p, timestamp);
    }

    function currentWeight(uint256 tokenId) external view returns (uint256) {
        return weightAt(tokenId, block.timestamp);
    }

    function _packWeight(Pack storage p, uint256 t) internal view returns (uint256) {
        if (p.ripped && p.rippedAt < t) t = p.rippedAt;
        if (t <= p.sealedAt) return tierBase(p.tier);
        return (tierBase(p.tier) * streakMultiplier(t - p.sealedAt)) / WAD;
    }

    function _epochOf(uint256 t) internal view returns (uint256) {
        return (t - startTime) / EPOCH;
    }

    function _epochEnd(uint256 e) internal view returns (uint256) {
        return startTime + (e + 1) * EPOCH;
    }

    /// @notice Total weight of active packs at time t, from the running sums. Exact only if maturity has been
    ///         processed up to t (every state-changing call does so).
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

    /// @dev Process maturity for every absolute day in (syncedDay, day].
    function _matureThrough(uint256 day) internal {
        uint256 d = syncedDay;
        uint256 steps;
        while (d < day && steps < MAX_STEPS) {
            d++;
            steps++;
            if (d >= 90) {
                Bucket storage b = maturityBucket[d - 90];
                if (b.base != 0) {
                    uncBase -= b.base;
                    uncBaseTime -= b.baseTime;
                    capBase += b.base;
                    delete maturityBucket[d - 90];
                }
            }
        }
        syncedDay = d;
    }

    /// @dev Close every epoch whose end is <= now.
    function _close() internal {
        uint256 target = _epochOf(block.timestamp); // epochs [0, target) have ended
        uint256 e = closedEpochs;
        uint256 steps;
        while (e < target && steps < MAX_STEPS) {
            uint256 end = _epochEnd(e);
            _matureThrough(end / 1 days);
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
        if (e == target) _matureThrough(block.timestamp / 1 days);
    }

    // ---------------------------------------------------------------- settlement

    /// @dev Accrue closed epochs for a pack. Stops at MAX_STEPS; remainder settles on the next call.
    function _settle(uint256 tokenId) internal {
        Pack storage p = packs[tokenId];
        uint256 e = p.nextEpoch;
        uint256 limit = closedEpochs;
        uint256 add;
        uint256 steps;
        while (e < limit && steps < MAX_STEPS) {
            if (p.ripped && _epochStart(e) >= p.rippedAt) break;
            uint256 end = _epochEnd(e);
            if (end > p.sealedAt) {
                uint256 rpw = epochRPW[e];
                if (rpw != 0) add += (rpw * _packWeight(p, end)) / P;
            }
            e++;
            steps++;
        }
        p.nextEpoch = uint64(e);
        if (add > 0) p.accrued += add;
    }

    function _epochStart(uint256 e) internal view returns (uint256) {
        return startTime + e * EPOCH;
    }

    function _pendingExtra(uint256 tokenId) internal view returns (uint256 add) {
        Pack storage p = packs[tokenId];
        uint256 e = p.nextEpoch;
        uint256 limit = closedEpochs;
        uint256 steps;
        while (e < limit && steps < MAX_STEPS) {
            if (p.ripped && _epochStart(e) >= p.rippedAt) break;
            uint256 end = _epochEnd(e);
            if (end > p.sealedAt) {
                uint256 rpw = epochRPW[e];
                if (rpw != 0) add += (rpw * _packWeight(p, end)) / P;
            }
            e++;
            steps++;
        }
    }

    // ---------------------------------------------------------------- hooks

    function onSeal(uint256 tokenId, uint8 tier) external {
        if (msg.sender != packVault) revert NotPackVault();
        _close();
        Pack storage p = packs[tokenId];
        p.sealedAt = uint64(block.timestamp);
        p.tier = tier;
        p.registered = true;
        p.nextEpoch = uint64(_epochOf(block.timestamp));
        uint256 base = tierBase(tier);
        uncBase += base;
        uncBaseTime += base * block.timestamp;
        Bucket storage b = maturityBucket[block.timestamp / 1 days];
        b.base += base;
        b.baseTime += base * block.timestamp;
        emit PackRegistered(tokenId, tier, block.timestamp);
    }

    function onRip(uint256 tokenId) external returns (uint256 finalWeight) {
        if (msg.sender != packVault) revert NotPackVault();
        _close();
        Pack storage p = packs[tokenId];
        if (!p.registered) revert UnknownPack();
        _settle(tokenId);
        finalWeight = _packWeight(p, block.timestamp);
        _remove(p);
        p.ripped = true;
        p.rippedAt = uint64(block.timestamp);
        emit PackRipped(tokenId, finalWeight);
    }

    function onPackTransfer(uint256 tokenId, address from, address) external {
        if (msg.sender != sealNFT) revert NotSealNFT();
        Pack storage p = packs[tokenId];
        if (!p.registered || p.ripped) return;
        _close();
        _settle(tokenId);
        uint256 amt = p.accrued;
        if (amt > 0) {
            p.accrued = 0;
            credit[from] += amt;
        }
        emit PackTransferSettled(tokenId, from, amt);
    }

    function _remove(Pack storage p) internal {
        uint256 base = tierBase(p.tier);
        uint256 sealedDay = uint256(p.sealedAt) / 1 days;
        bool matured = syncedDay >= sealedDay + 90 && block.timestamp >= uint256(p.sealedAt) + CAP;
        // Day granularity: a pack sealed on day D is moved by _matureThrough when day D + 90 is processed.
        if (syncedDay >= sealedDay + 90) {
            capBase -= base;
        } else {
            uncBase -= base;
            uncBaseTime -= base * p.sealedAt;
            Bucket storage b = maturityBucket[sealedDay];
            b.base -= base;
            b.baseTime -= base * p.sealedAt;
        }
        matured;
    }

    // ---------------------------------------------------------------- claims

    function pendingRewards(uint256 tokenId) external view returns (uint256) {
        Pack storage p = packs[tokenId];
        if (!p.registered) return 0;
        return p.accrued + _pendingExtra(tokenId);
    }

    function claim(uint256 tokenId) external nonReentrant returns (uint256 amount) {
        if (ISealNFTOwner(sealNFT).ownerOf(tokenId) != msg.sender) revert NotOwner();
        _close();
        Pack storage p = packs[tokenId];
        if (!p.registered) revert UnknownPack();
        _settle(tokenId);
        amount = p.accrued;
        if (amount == 0) revert NothingToClaim();
        p.accrued = 0;
        totalClaimed += amount;
        _send(msg.sender, amount);
        emit Claimed(tokenId, msg.sender, amount);
    }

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
