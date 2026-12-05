// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { Leg, IBarqPool, IERC20Min } from "./interfaces/IBarq.sol";

/**
 * @title BarqExecutor
 * @notice Barq's hands on one chain. Holds USDC inventory and executes the legs Barq sends
 *         through the Reactive callback proxy. It never reverts on a failed trade: it reports
 *         the outcome as an event so Barq can react to it, because a revert would be invisible
 *         to the reactive side.
 * @dev All legs for one side of an arb run atomically: either every leg on this chain fills,
 *      or none do and `LegsFailed` is emitted.
 */
contract BarqExecutor is AbstractPayer {
    IBarqPool public immutable pool;
    IERC20Min public immutable usdc;
    address public immutable owner;

    /// @notice Address of the Barq reactive contract on Reactive Network. Set once after deployment.
    address public barq;

    /// @notice The vault whose depositors fund this executor. Set once; only on the vault's chain.
    address public vault;

    /// @notice Chaos switch for demos: the next leg batch is reported as failed, as if liquidity vanished.
    bool public failNext;

    event LegsFilled(
        uint256 indexed arbId,
        uint8 indexed side,
        uint256 originTs,
        uint256 execTs,
        int256 cashFlow,
        uint256 usdcBalance
    );
    event LegsFailed(
        uint256 indexed arbId,
        uint8 indexed side,
        uint256 originTs,
        uint256 execTs,
        bytes reason,
        uint256 usdcBalance
    );
    event LegsUnwound(
        uint256 indexed arbId,
        uint8 indexed side,
        bool success,
        uint256 execTs,
        int256 cashFlow,
        uint256 usdcBalance
    );
    /// @notice Net asset value of this executor: cash plus open option positions marked at the pool's quotes.
    event Nav(uint256 value, uint256 timestamp);
    event BarqSet(address barq);
    event VaultSet(address vault);
    event ChaosArmed(bool armed);

    error NotOwner();
    error NotBarq(address sender, address expected);
    error AlreadySet();
    error OnlySelf();

    constructor(IPayable callbackProxy_, IBarqPool pool_) payable AbstractPayer(callbackProxy_) {
        pool = pool_;
        usdc = pool_.usdc();
        owner = msg.sender;
        usdc.approve(address(pool_), type(uint256).max);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev The callback proxy overwrites the first payload argument with the sending reactive contract.
    modifier onlyBarq(address sender_) {
        if (sender_ != barq || sender_ == address(0)) revert NotBarq(sender_, barq);
        _;
    }

    // ------------------------------------------------------------------ admin

    function setBarq(address barq_) external onlyOwner {
        if (barq != address(0)) revert AlreadySet();
        barq = barq_;
        emit BarqSet(barq_);
    }

    function setVault(address vault_) external onlyOwner {
        if (vault != address(0)) revert AlreadySet();
        vault = vault_;
        emit VaultSet(vault_);
    }

    /// @notice Sends capital back to the vault (to pay a withdrawal) or to the owner.
    function release(address to, uint256 amount) external {
        if (msg.sender != vault && msg.sender != owner) revert NotOwner();
        usdc.transfer(to, amount);
    }

    /// @notice Emits the current NAV so Barq can relay it to the vault on the other chain.
    function pokeNav() external {
        emit Nav(nav(), block.timestamp);
    }

    /// @notice Cash plus every open position, marked at the pool's current premium (or its payoff once settled).
    function nav() public view returns (uint256 value) {
        value = _bal();
        uint256 cap_ = pool.cap();
        for (uint8 e = 0; e < 2; e++) {
            bool done = pool.settled(e);
            uint256 sp = done ? pool.settlePrice(e) : 0;
            for (uint8 k = 0; k < 4; k++) {
                uint256 l = pool.longOf(address(this), e, k);
                uint256 s = pool.shortOf(address(this), e, k);
                if (l == 0 && s == 0) continue;
                uint256 v;
                if (done) {
                    uint256 kk = pool.strikes(k);
                    v = sp > kk ? sp - kk : 0;
                } else {
                    v = pool.premiumOf(e, k);
                }
                if (v > cap_) v = cap_;
                value += l * v + s * (cap_ - v);
            }
        }
    }

    function armChaos(bool armed) external onlyOwner {
        failNext = armed;
        emit ChaosArmed(armed);
    }

    function withdraw(address to, uint256 usdcAmount, uint256 ethAmount) external onlyOwner {
        if (usdcAmount > 0) usdc.transfer(to, usdcAmount);
        if (ethAmount > 0) payable(to).transfer(ethAmount);
    }

    // ------------------------------------------------------------------ callbacks from Barq

    /// @notice Executes one side of an arbitrage.
    function executeLegs(address rvm, uint256 arbId, uint8 side, Leg[] calldata legs, uint256 originTs)
        external
        onlyServiceProvider
        onlyBarq(rvm)
    {
        if (failNext) {
            failNext = false;
            emit LegsFailed(arbId, side, originTs, block.timestamp, bytes("chaos: liquidity pulled"), _bal());
            return;
        }

        uint256 before = _bal();
        try this.runLegs(legs, false) {
            emit LegsFilled(arbId, side, originTs, block.timestamp, int256(_bal()) - int256(before), _bal());
        } catch (bytes memory reason) {
            emit LegsFailed(arbId, side, originTs, block.timestamp, reason, _bal());
        }
        emit Nav(nav(), block.timestamp);
    }

    /// @notice Reverses a side that filled when the other side did not. No price limits: getting flat beats waiting.
    function unwindLegs(address rvm, uint256 arbId, uint8 side, Leg[] calldata legs)
        external
        onlyServiceProvider
        onlyBarq(rvm)
    {
        uint256 before = _bal();
        try this.runLegs(legs, true) {
            emit LegsUnwound(arbId, side, true, block.timestamp, int256(_bal()) - int256(before), _bal());
        } catch {
            emit LegsUnwound(arbId, side, false, block.timestamp, 0, _bal());
        }
        emit Nav(nav(), block.timestamp);
    }

    /// @dev External so it can be wrapped in try/catch for all-or-nothing execution. Only callable by itself.
    function runLegs(Leg[] calldata legs, bool reverse) external {
        if (msg.sender != address(this)) revert OnlySelf();
        for (uint256 i = 0; i < legs.length; i++) {
            Leg calldata l = legs[i];
            bool buying = reverse ? !l.isBuy : l.isBuy;
            if (buying) {
                pool.buy(l.expiry, l.strike, l.qty, reverse ? type(uint256).max : l.limit);
            } else {
                pool.sell(l.expiry, l.strike, l.qty, reverse ? 0 : l.limit);
            }
        }
    }

    /// @notice Pays any outstanding callback debt from this contract's ETH balance.
    function coverDebt() external {
        _coverDebt();
    }

    function _bal() internal view returns (uint256) {
        return usdc.balanceOf(address(this));
    }
}
