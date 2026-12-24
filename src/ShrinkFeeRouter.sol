// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IStreakFund {
    function fundRewards() external payable;
}

/// @title ShrinkFeeRouter
/// @notice Non-custodial, immutable ETH splitter for Shrink Wrapped ($SHRINK) on Ink L2 (57073).
///         Receives Hookit creator/hook ETH fees and splits them on `distribute()` between
///         ShrinkStreakVault.fundRewards() and the QUOTRONS Rewards Converter / Terminal Pot.
/// @dev Zero custody: no owner, no admin, no withdraw, no sweep, no upgrade. ETH can only ever leave to the two
///      immutable destinations, in the fixed ratio set at deployment. Anyone may call `distribute()` or
///      `flushQuotrons()`. Strictly ETH-denominated (no xStocks).
///      On Ink, the QUOTRONS Rewards Converter (0x5Fb504eE305e3d124FA8d7FC5DbfA670F34fe66B) accepts plain ETH and
///      credits it to unassignedWeth. If the converter ever rejects ETH (e.g., paused or migrated), `distribute()`
///      still funds ShrinkStreakVault without reverting and parks the QUOTRONS share in `quotronsPending` so anyone
///      can retry delivery later via `flushQuotrons()`.
contract ShrinkFeeRouter {
    address payable public immutable streakVault;
    address payable public immutable quotronsConverter;
    /// @notice Share of each distribution sent to ShrinkStreakVault, in bps (rest goes to QUOTRONS).
    uint16 public immutable streakBps;

    uint256 public totalReceived;
    uint256 public totalToStreak;
    uint256 public totalToQuotrons;
    /// @notice ETH owed to the QUOTRONS converter that could not be delivered yet (retryable via flushQuotrons).
    uint256 public quotronsPending;

    uint256 private _lock = 1;

    event FeesReceived(address indexed from, uint256 amount);
    event Distributed(uint256 toStreak, uint256 toQuotrons, bool quotronsDelivered);
    event QuotronsDeliveryDeferred(uint256 amount, uint256 totalPending);
    event QuotronsFlushed(uint256 amount);

    error BadConfig();
    error NothingToDistribute();
    error EthTransferFailed();
    error Reentrant();

    constructor(address payable streakVault_, address payable quotronsConverter_, uint16 streakBps_) {
        if (streakVault_ == address(0) || streakVault_.code.length == 0) revert BadConfig();
        if (quotronsConverter_ == address(0) || quotronsConverter_.code.length == 0) revert BadConfig();
        if (streakBps_ == 0 || streakBps_ > 10_000) revert BadConfig();
        streakVault = streakVault_;
        quotronsConverter = quotronsConverter_;
        streakBps = streakBps_;
    }

    receive() external payable {
        totalReceived += msg.value;
        emit FeesReceived(msg.sender, msg.value);
    }

    /// @notice Split the router's newly available ETH balance between the streak vault and the QUOTRONS Terminal Pot.
    /// @dev Excludes `quotronsPending` so deferred QUOTRONS ETH is never re-split. If the QUOTRONS converter rejects
    ///      ETH, the streak vault is still funded and the QUOTRONS share is parked in `quotronsPending`.
    function distribute() external returns (uint256 toStreak, uint256 toQuotrons) {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        uint256 avail = address(this).balance - quotronsPending;
        if (avail == 0) revert NothingToDistribute();
        toStreak = (avail * streakBps) / 10_000;
        toQuotrons = avail - toStreak;
        totalToStreak += toStreak;

        if (toStreak > 0) {
            try IStreakFund(streakVault).fundRewards{value: toStreak}() {}
            catch {
                revert EthTransferFailed();
            }
        }

        bool delivered = true;
        if (toQuotrons > 0) {
            (bool ok,) = quotronsConverter.call{value: toQuotrons}("");
            if (ok) {
                totalToQuotrons += toQuotrons;
            } else {
                delivered = false;
                quotronsPending += toQuotrons;
                emit QuotronsDeliveryDeferred(toQuotrons, quotronsPending);
            }
        }
        emit Distributed(toStreak, toQuotrons, delivered);
        _lock = 1;
    }

    /// @notice Permissionless retry to deliver any deferred `quotronsPending` ETH to the QUOTRONS converter.
    function flushQuotrons() external returns (uint256 flushed) {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        flushed = quotronsPending;
        if (flushed == 0) revert NothingToDistribute();
        quotronsPending = 0;
        totalToQuotrons += flushed;
        (bool ok,) = quotronsConverter.call{value: flushed}("");
        if (!ok) revert EthTransferFailed();
        emit QuotronsFlushed(flushed);
        _lock = 1;
    }
}
