// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { Leg } from "./interfaces/IBarq.sol";

interface IBarqExecutor {
    function executeLegs(address rvm, uint256 arbId, uint8 side, Leg[] calldata legs, uint256 originTs) external;
    function unwindLegs(address rvm, uint256 arbId, uint8 side, Leg[] calldata legs) external;
}

/**
 * @title Barq
 * @notice The reactive brain. Lives on Reactive Network, watches two option pools on two chains,
 *         and keeps one merged volatility surface (2 expiries x 4 strikes x 2 venues).
 *
 *         Every quote change is checked against four model-free no-arbitrage rules:
 *           1. SAME_STRIKE  same series priced differently across chains
 *           2. VERTICAL     a higher strike call priced above a lower strike call
 *           3. BUTTERFLY    the middle strike priced above the average of its neighbours
 *           4. CALENDAR     a near-dated call priced above the far-dated call at the same strike
 *         Any violation (a "crease") is traded away with legs that cannot lose at expiry.
 *
 *         Cross-chain execution is not atomic, so each arb runs a small state machine:
 *           PENDING -> DONE                         both sides filled
 *           PENDING -> FAILING -> UNWINDING -> UNWOUND   one side failed, the filled side is reversed
 *           PENDING -> ABORTED                      nothing filled
 *         Executors report back with events Barq subscribes to. A timestamp deadline, checked on
 *         every event and on a ~110s cron tick, catches sides that never report.
 */
contract Barq is AbstractReactive {
    // ------------------------------------------------------------------ constants

    uint8 internal constant NE = 2;
    uint8 internal constant NK = 4;

    address internal constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;
    /// @dev Every 100 Lasna blocks (~110s). A 10-block cron cost ~2 REACT/hour on testnet before any trading.
    uint256 internal constant CRON100_TOPIC_0 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    uint256 internal constant QUOTE_T0 = uint256(keccak256("Quote(uint8,uint8,uint256,uint256)"));
    uint256 internal constant FILLED_T0 = uint256(keccak256("LegsFilled(uint256,uint8,uint256,uint256,int256,uint256)"));
    uint256 internal constant FAILED_T0 = uint256(keccak256("LegsFailed(uint256,uint8,uint256,uint256,bytes,uint256)"));
    uint256 internal constant UNWOUND_T0 = uint256(keccak256("LegsUnwound(uint256,uint8,bool,uint256,int256,uint256)"));
    uint256 internal constant NAV_T0 = uint256(keccak256("Nav(uint256,uint256)"));

    uint8 public constant KIND_SAME_STRIKE = 1;
    uint8 public constant KIND_VERTICAL = 2;
    uint8 public constant KIND_BUTTERFLY = 3;
    uint8 public constant KIND_CALENDAR = 4;

    enum Status { NONE, PENDING, DONE, FAILING, UNWINDING, UNWOUND, ABORTED }

    // ------------------------------------------------------------------ types

    struct Venue {
        uint256 chainId;
        address pool;
        address executor;
    }

    struct Params {
        uint256 minEdge;      // minimum total edge to act on, USDC 6dp
        uint64 qty;           // option units per arb
        uint16 slippageBps;   // limit price tolerance on every leg
        uint32 timeoutSecs;   // how long a side may stay silent before Barq acts
        uint64 gasLimit;      // callback gas limit
        uint256 cap;          // pool collateral per written unit, USDC 6dp
        uint16 impactBps;     // expected venue price impact per unit, used to avoid overshooting
    }

    struct Arb {
        Status status;
        uint8 kind;
        uint8 expiry;
        uint8 strike;
        uint8 sidesMask;
        uint8 filledMask;
        uint8 failedMask;
        uint8 unwindMask;
        uint64 originTs;
        uint64 deadline;
        int256 edge;
    }

    struct Pick {
        uint8 v;
        uint256 p;
    }

    // ------------------------------------------------------------------ state

    address public immutable owner;
    Venue[2] public venues;

    /// @notice The vault on venue 0's chain. Barq relays venue 1's executor NAV to it.
    address public immutable vault;
    Params public params;
    bool public paused;

    uint256[NK][NE][2] internal _px;   // [venue][expiry][strike]
    uint256 public seenMask;           // one bit per (venue, expiry, strike), 16 bits when full
    uint256[2] public lastQuoteTs;
    uint256[2] public inventory;       // executor USDC, as last reported

    uint256 public nextArbId = 1;
    uint256 public activeArb;
    mapping(uint256 => Arb) public arbs;
    mapping(uint256 => mapping(uint8 => Leg[])) internal _legs;

    // ------------------------------------------------------------------ events

    event SurfacePoint(uint8 indexed venue, uint8 indexed expiry, uint8 indexed strike, uint256 premium, uint256 originTs);
    event CreaseFound(
        uint256 indexed arbId, uint8 indexed kind, uint8 expiry, uint8 strike, int256 edge, uint256 originTs, uint256 originChainId, uint256 originTxHash
    );
    event SideDispatched(uint256 indexed arbId, uint8 indexed side, uint256 legCount);
    event SideFilled(uint256 indexed arbId, uint8 indexed side, uint256 originTs, uint256 execTs, int256 cashFlow);
    event SideFailed(uint256 indexed arbId, uint8 indexed side, bytes reason);
    event ArbCompleted(uint256 indexed arbId, int256 edge);
    event UnwindDispatched(uint256 indexed arbId, uint8 indexed side, string why);
    event ArbUnwound(uint256 indexed arbId, uint8 indexed side, bool success, int256 cashFlow);
    event ArbAborted(uint256 indexed arbId, string why);
    event NavRelayed(uint256 value, uint256 originTs);
    event InventoryShort(uint8 indexed venue, uint256 needed, uint256 available);
    event CreaseTooThin(uint8 indexed kind, uint8 expiry, uint8 strike, int256 edge, uint256 impactCost);

    error NotOwner();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ setup

    constructor(Venue memory a, Venue memory b, Params memory p, uint256[2] memory inventory_, address vault_) payable {
        owner = msg.sender;
        vault = vault_;
        venues[0] = a;
        venues[1] = b;
        params = p;
        inventory = inventory_;

        for (uint8 v = 0; v < 2; v++) {
            Venue memory ven = v == 0 ? a : b;
            SYSTEM.subscribe(ven.chainId, ven.pool, QUOTE_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(ven.chainId, ven.executor, FILLED_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(ven.chainId, ven.executor, FAILED_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(ven.chainId, ven.executor, UNWOUND_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        if (vault_ != address(0)) {
            SYSTEM.subscribe(b.chainId, b.executor, NAV_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        SYSTEM.subscribe(block.chainid, CRON_SOURCE, CRON100_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    // ------------------------------------------------------------------ reactive entry point

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        _checkTimeout();
        if (log_.topic0 == CRON100_TOPIC_0) return;

        (bool known, uint8 v) = _venueOf(log_.chainId, log_.contractAddress);
        if (!known) return;

        if (log_.topic0 == NAV_T0) {
            if (v == 1 && log_.contractAddress == venues[1].executor && vault != address(0)) _relayNav(log_.data);
            return;
        }

        if (log_.topic0 == QUOTE_T0 && log_.contractAddress == venues[v].pool) {
            _onQuote(v, uint8(log_.topic1), uint8(log_.topic2), log_.data, log_.txHash);
        } else if (log_.contractAddress == venues[v].executor) {
            uint256 arbId = log_.topic1;
            uint8 side = uint8(log_.topic2);
            if (side != v) return; // a side is always reported by its own venue
            if (log_.topic0 == FILLED_T0) {
                _onFilled(arbId, side, log_.data, log_.txHash);
            } else if (log_.topic0 == FAILED_T0) {
                _onFailed(arbId, side, log_.data);
            } else if (log_.topic0 == UNWOUND_T0) {
                _onUnwound(arbId, side, log_.data);
            }
        }
    }

    // ------------------------------------------------------------------ handlers

    function _onQuote(uint8 v, uint8 e, uint8 k, bytes calldata data, uint256 txHash) internal {
        if (e >= NE || k >= NK) return;
        (uint256 premium, uint256 ts) = abi.decode(data, (uint256, uint256));
        _px[v][e][k] = premium;
        seenMask |= 1 << (v * 8 + e * 4 + k);
        lastQuoteTs[v] = ts;
        emit SurfacePoint(v, e, k, premium, ts);

        if (activeArb == 0) _scan(ts, venues[v].chainId, txHash);
    }

    function _onFilled(uint256 arbId, uint8 side, bytes calldata data, uint256 txHash) internal {
        Arb storage a = arbs[arbId];
        uint8 bit = uint8(1 << side);
        if (a.status == Status.NONE || a.sidesMask & bit == 0 || a.filledMask & bit != 0) return;

        (uint256 originTs, uint256 execTs, int256 cashFlow, uint256 bal) =
            abi.decode(data, (uint256, uint256, int256, uint256));
        inventory[side] = bal;
        a.filledMask |= bit;
        emit SideFilled(arbId, side, originTs, execTs, cashFlow);

        if (a.status == Status.PENDING) {
            if (a.filledMask == a.sidesMask) {
                a.status = Status.DONE;
                activeArb = 0;
                emit ArbCompleted(arbId, a.edge);
                _scan(execTs, venues[side].chainId, txHash);
            }
        } else if (a.status == Status.FAILING || a.status == Status.ABORTED || a.status == Status.UNWINDING) {
            // The other side already failed or timed out: this late fill leaves us one-legged, so reverse it.
            _dispatchUnwind(arbId, side, "late fill after failure");
        }
    }

    function _onFailed(uint256 arbId, uint8 side, bytes calldata data) internal {
        Arb storage a = arbs[arbId];
        uint8 bit = uint8(1 << side);
        if (a.status == Status.NONE || a.sidesMask & bit == 0 || a.failedMask & bit != 0 || a.filledMask & bit != 0) {
            return;
        }

        (,, bytes memory reason, uint256 bal) = abi.decode(data, (uint256, uint256, bytes, uint256));
        inventory[side] = bal;
        a.failedMask |= bit;
        emit SideFailed(arbId, side, reason);

        if (a.status != Status.PENDING && a.status != Status.FAILING) return;

        if (a.filledMask != 0) {
            _unwindFilledSides(arbId, "other side failed");
        } else if (a.failedMask == a.sidesMask) {
            a.status = Status.ABORTED;
            activeArb = 0;
            emit ArbAborted(arbId, "all sides failed");
        } else {
            a.status = Status.FAILING; // wait for the other side's report or the deadline
        }
    }

    function _onUnwound(uint256 arbId, uint8 side, bytes calldata data) internal {
        Arb storage a = arbs[arbId];
        uint8 bit = uint8(1 << side);
        if (a.unwindMask & bit == 0) return;

        (bool success,, int256 cashFlow, uint256 bal) = abi.decode(data, (bool, uint256, int256, uint256));
        inventory[side] = bal;
        a.unwindMask &= ~bit;
        emit ArbUnwound(arbId, side, success, cashFlow);

        if (a.unwindMask == 0) {
            a.status = Status.UNWOUND;
            if (activeArb == arbId) activeArb = 0;
        }
    }

    /// @dev Keeps the vault's share price honest across chains: the Unichain side's value, delivered to Base.
    function _relayNav(bytes calldata data) internal {
        (uint256 value, uint256 ts) = abi.decode(data, (uint256, uint256));
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: venues[0].chainId,
                recipient: vault,
                gasLimit: params.gasLimit,
                payload: abi.encodeWithSignature("reportRemote(address,uint256,uint256)", address(0), value, ts)
            })
        );
        emit NavRelayed(value, ts);
    }

    function _checkTimeout() internal {
        uint256 id = activeArb;
        if (id == 0) return;
        Arb storage a = arbs[id];
        if (block.timestamp <= a.deadline) return;
        if (a.status != Status.PENDING && a.status != Status.FAILING) return;

        if (a.filledMask != 0) {
            _unwindFilledSides(id, "deadline passed");
        } else {
            a.status = Status.ABORTED;
            activeArb = 0;
            emit ArbAborted(id, "deadline passed");
        }
    }

    function _unwindFilledSides(uint256 arbId, string memory why) internal {
        Arb storage a = arbs[arbId];
        a.status = Status.UNWINDING;
        for (uint8 s = 0; s < 2; s++) {
            if (a.filledMask & (1 << s) != 0) _dispatchUnwind(arbId, s, why);
        }
    }

    function _dispatchUnwind(uint256 arbId, uint8 side, string memory why) internal {
        Arb storage a = arbs[arbId];
        uint8 bit = uint8(1 << side);
        if (a.unwindMask & bit != 0) return;
        a.unwindMask |= bit;
        a.status = Status.UNWINDING;
        activeArb = arbId;

        _callback(
            side,
            abi.encodeCall(IBarqExecutor.unwindLegs, (address(0), arbId, side, _legs[arbId][side]))
        );
        emit UnwindDispatched(arbId, side, why);
    }

    // ------------------------------------------------------------------ crease detection

    function _scan(uint256 originTs, uint256 originChainId, uint256 originTx) internal {
        if (paused || seenMask != 0xFFFF) return;

        uint8 bestKind;
        uint8 bestE;
        uint8 bestK;
        int256 best;

        for (uint8 e = 0; e < NE; e++) {
            for (uint8 k = 0; k < NK; k++) {
                // 1. same series, two prices
                Pick memory lo = _lo(e, k);
                Pick memory hi = _hi(e, k);
                if (lo.v != hi.v) {
                    int256 edge = int256(hi.p) - int256(lo.p);
                    if (edge > best) (best, bestKind, bestE, bestK) = (edge, KIND_SAME_STRIKE, e, k);
                }
                // 2. vertical: C(k+1) must not exceed C(k)
                if (k + 1 < NK) {
                    int256 edge = int256(_hi(e, k + 1).p) - int256(lo.p);
                    if (edge > best) (best, bestKind, bestE, bestK) = (edge, KIND_VERTICAL, e, k);
                }
                // 3. butterfly around k: C(k-1) - 2C(k) + C(k+1) must be >= 0 (strikes equally spaced)
                if (k >= 1 && k + 1 < NK) {
                    int256 edge = 2 * int256(hi.p) - int256(_lo(e, k - 1).p) - int256(_lo(e, k + 1).p);
                    if (edge > best) (best, bestKind, bestE, bestK) = (edge, KIND_BUTTERFLY, e, k);
                }
            }
        }
        // 4. calendar: near-dated call must not exceed far-dated call at the same strike
        for (uint8 k = 0; k < NK; k++) {
            int256 edge = int256(_hi(0, k).p) - int256(_lo(1, k).p);
            if (edge > best) (best, bestKind, bestE, bestK) = (edge, KIND_CALENDAR, 0, k);
        }

        if (bestKind == 0) return;
        int256 total = best * int256(uint256(params.qty));
        if (total < int256(params.minEdge)) return;

        _dispatch(bestKind, bestE, bestK, total, originTs, originChainId, originTx);
    }

    function _dispatch(
        uint8 kind, uint8 e, uint8 k, int256 edge, uint256 originTs, uint256 originChainId, uint256 originTx
    ) internal {
        Leg[4] memory legs;
        uint8[4] memory where;
        uint8 n;
        uint64 q = params.qty;

        if (kind == KIND_SAME_STRIKE) {
            Pick memory lo = _lo(e, k);
            Pick memory hi = _hi(e, k);
            (legs[0], where[0]) = (_buy(e, k, q, lo.p), lo.v);
            (legs[1], where[1]) = (_sell(e, k, q, hi.p), hi.v);
            n = 2;
        } else if (kind == KIND_VERTICAL) {
            Pick memory lo = _lo(e, k);
            Pick memory hi = _hi(e, k + 1);
            (legs[0], where[0]) = (_buy(e, k, q, lo.p), lo.v);
            (legs[1], where[1]) = (_sell(e, k + 1, q, hi.p), hi.v);
            n = 2;
        } else if (kind == KIND_BUTTERFLY) {
            Pick memory w1 = _lo(e, k - 1);
            Pick memory body = _hi(e, k);
            Pick memory w2 = _lo(e, k + 1);
            (legs[0], where[0]) = (_buy(e, k - 1, q, w1.p), w1.v);
            (legs[1], where[1]) = (_sell(e, k, 2 * q, body.p), body.v);
            (legs[2], where[2]) = (_buy(e, k + 1, q, w2.p), w2.v);
            n = 3;
        } else {
            Pick memory far = _lo(1, k);
            Pick memory near = _hi(0, k);
            (legs[0], where[0]) = (_buy(1, k, q, far.p), far.v);
            (legs[1], where[1]) = (_sell(0, k, q, near.p), near.v);
            n = 2;
        }

        // A crease is only worth trading if it survives the price impact of trading it.
        // Without this, a trade can push prices past fair and open the mirror-image crease,
        // and Barq would chase its own tail across the two chains.
        uint256 impactCost;
        for (uint8 i = 0; i < n; i++) {
            impactCost += (_px[where[i]][legs[i].expiry][legs[i].strike] * legs[i].qty * params.impactBps) / 10_000;
        }
        if (edge < int256(impactCost)) {
            emit CreaseTooThin(kind, e, k, edge, impactCost);
            return;
        }

        // Inventory check per venue, using the executors' last reported balances.
        uint256[2] memory need;
        for (uint8 i = 0; i < n; i++) {
            uint256 p = _px[where[i]][legs[i].expiry][legs[i].strike];
            need[where[i]] += legs[i].isBuy ? p * legs[i].qty : (params.cap > p ? (params.cap - p) * legs[i].qty : 0);
        }
        for (uint8 v = 0; v < 2; v++) {
            if (need[v] > inventory[v]) {
                emit InventoryShort(v, need[v], inventory[v]);
                return;
            }
        }

        uint256 id = nextArbId++;
        Arb storage a = arbs[id];
        a.status = Status.PENDING;
        a.kind = kind;
        a.expiry = e;
        a.strike = k;
        a.originTs = uint64(originTs);
        a.deadline = uint64(block.timestamp + params.timeoutSecs);
        a.edge = edge;
        activeArb = id;
        emit CreaseFound(id, kind, e, k, edge, originTs, originChainId, originTx);

        for (uint8 i = 0; i < n; i++) {
            _legs[id][where[i]].push(legs[i]);
            a.sidesMask |= uint8(1 << where[i]);
        }
        for (uint8 s = 0; s < 2; s++) {
            if (a.sidesMask & (1 << s) == 0) continue;
            _callback(
                s,
                abi.encodeCall(IBarqExecutor.executeLegs, (address(0), id, s, _legs[id][s], originTs))
            );
            emit SideDispatched(id, s, _legs[id][s].length);
        }
    }

    // ------------------------------------------------------------------ helpers

    function _callback(uint8 v, bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: venues[v].chainId,
                recipient: venues[v].executor,
                gasLimit: params.gasLimit,
                payload: payload
            })
        );
    }

    /// @dev Ties break opposite ways in _lo and _hi, so a trade on an even surface spreads its legs
    ///      across both chains instead of piling every leg onto one venue's price impact.
    function _lo(uint8 e, uint8 k) internal view returns (Pick memory) {
        return _px[0][e][k] < _px[1][e][k] ? Pick(0, _px[0][e][k]) : Pick(1, _px[1][e][k]);
    }

    function _hi(uint8 e, uint8 k) internal view returns (Pick memory) {
        return _px[0][e][k] >= _px[1][e][k] ? Pick(0, _px[0][e][k]) : Pick(1, _px[1][e][k]);
    }

    function _buy(uint8 e, uint8 k, uint64 q, uint256 p) internal view returns (Leg memory) {
        return Leg(e, k, true, q, (p * (10_000 + params.slippageBps)) / 10_000);
    }

    function _sell(uint8 e, uint8 k, uint64 q, uint256 p) internal view returns (Leg memory) {
        return Leg(e, k, false, q, (p * (10_000 - params.slippageBps)) / 10_000);
    }

    function _venueOf(uint256 chainId, address c) internal view returns (bool, uint8) {
        for (uint8 v = 0; v < 2; v++) {
            if (venues[v].chainId == chainId && (venues[v].pool == c || venues[v].executor == c)) return (true, v);
        }
        return (false, 0);
    }

    // ------------------------------------------------------------------ views

    function surfaceOf(uint8 v) external view returns (uint256[NK][NE] memory) {
        return _px[v];
    }

    function legsOf(uint256 arbId, uint8 side) external view returns (Leg[] memory) {
        return _legs[arbId][side];
    }

    // ------------------------------------------------------------------ owner

    function setParams(Params calldata p) external onlyOwner {
        params = p;
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
    }

    function setInventory(uint256[2] calldata inv) external onlyOwner {
        inventory = inv;
    }

    /// @notice Manual scan, for when the surface is creased but no new quote has arrived.
    function rescan() external onlyOwner {
        if (activeArb == 0) _scan(block.timestamp, block.chainid, 0);
    }

    /// @notice Escape hatch if an arb gets stuck (for example an unwind that never reports).
    function clearActive() external onlyOwner {
        activeArb = 0;
    }

    function withdraw(address payable to, uint256 amount) external onlyOwner {
        to.transfer(amount);
    }

    function coverDebt() external {
        _coverDebt();
    }
}
