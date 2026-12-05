// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/**
 * @title BarqSpot
 * @notice Barq on real markets. Watches two live Uniswap v3 WETH/USDC pools, one on Base Sepolia and one on
 *         Unichain Sepolia. When the price of ETH differs by more than `minGapBps`, it buys ETH where it's cheap
 *         and sells ETH where it's expensive, on both chains at once, through Reactive callbacks.
 *
 *         Same safety model as Barq: each side reports back; if one side fails, the side that filled is swapped
 *         back. Barq ignores swaps made by its own executors, so it only reacts to outside market activity.
 */
contract BarqSpot is AbstractReactive {
    uint256 internal constant SWAP_T0 = uint256(keccak256("Swap(address,address,int256,int256,uint160,uint128,int24)"));
    uint256 internal constant FILLED_T0 = uint256(keccak256("Filled(uint256,uint8,uint256,uint256,uint256,uint256)"));
    uint256 internal constant FAILED_T0 = uint256(keccak256("Failed(uint256,uint8,uint256,uint256,bytes)"));
    uint256 internal constant UNWOUND_T0 = uint256(keccak256("Unwound(uint256,uint8,bool,uint256)"));

    enum Status { NONE, PENDING, DONE, UNWINDING, UNWOUND, ABORTED }

    struct Venue {
        uint256 chainId;
        address pool;
        address executor;
    }

    struct Arb {
        Status status;
        uint8 cheap;      // venue where ETH was bought
        uint8 filledMask;
        uint8 failedMask;
        uint64 originTs;
        uint256 gapBps;
        uint256 boughtEth; // WETH received on the cheap side (for unwind)
        uint256 soldUsdc;  // USDC received on the rich side (for unwind)
    }

    address public immutable owner;
    Venue[2] public venues;
    uint256 public minGapBps;
    uint256 public usdcIn;   // USDC spent buying ETH on the cheap chain (6dp)
    uint256 public wethIn;   // WETH sold on the rich chain (18dp)
    uint64 public gasLimit;
    uint256 public cooldown; // seconds between arbs

    uint160[2] public sqrtPrice;
    uint256 public nextArbId = 1;
    uint256 public activeArb;
    uint256 public lastArbAt;
    mapping(uint256 => Arb) public arbs;

    event PriceSeen(uint8 indexed venue, uint256 ethPriceE6, uint256 originTs);
    event GapFound(uint256 indexed arbId, uint8 cheap, uint256 gapBps, uint256 cheapPriceE6, uint256 richPriceE6, uint256 originChainId, uint256 originTxHash);
    event ArbCompleted(uint256 indexed arbId, uint256 boughtEth, uint256 soldUsdc);
    event UnwindSent(uint256 indexed arbId, uint8 side);
    event ArbEnded(uint256 indexed arbId, uint8 status);

    constructor(Venue memory a, Venue memory b, uint256 minGapBps_, uint256 usdcIn_, uint256 wethIn_, uint64 gasLimit_, uint256 cooldown_)
        payable
    {
        owner = msg.sender;
        venues[0] = a;
        venues[1] = b;
        minGapBps = minGapBps_;
        usdcIn = usdcIn_;
        wethIn = wethIn_;
        gasLimit = gasLimit_;
        cooldown = cooldown_;
        for (uint8 v = 0; v < 2; v++) {
            Venue memory x = v == 0 ? a : b;
            SYSTEM.subscribe(x.chainId, x.pool, SWAP_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(x.chainId, x.executor, FILLED_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(x.chainId, x.executor, FAILED_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(x.chainId, x.executor, UNWOUND_T0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
    }

    /// @dev USDC per ETH, 6 decimals, for a pool where token0 = USDC (6dp) and token1 = WETH (18dp).
    function ethPriceE6(uint160 sp) public pure returns (uint256) {
        // raw price token1/token0 = sp^2 / 2^192 ; ETH in USDC = 1e12 / raw ; in 6dp: 1e18 * 2^192 / sp^2
        uint256 q = (uint256(1) << 96) * 1e9 / sp; // 2^96 * 1e9 / sp
        return q * q;                               // 2^192 * 1e18 / sp^2 = USDC per ETH with 6 decimals
    }

    function react(LogRecord calldata log_) external onlySystem {
        uint8 v = log_.chainId == venues[0].chainId ? 0 : log_.chainId == venues[1].chainId ? 1 : 2;
        if (v == 2) return;

        if (log_.topic0 == SWAP_T0 && log_.contractAddress == venues[v].pool) {
            (,, uint160 sp,,) = abi.decode(log_.data, (int256, int256, uint160, uint128, int24));
            sqrtPrice[v] = sp;
            emit PriceSeen(v, ethPriceE6(sp), block.timestamp);
            // only outside activity can start an arb: ignore our own executors' swaps
            address sender = address(uint160(log_.topic1));
            if (sender == venues[0].executor || sender == venues[1].executor) return;
            _maybeArb(log_.chainId, log_.txHash);
            return;
        }
        if (log_.contractAddress != venues[v].executor) return;
        uint256 id = log_.topic1;
        Arb storage a = arbs[id];
        if (a.status == Status.NONE) return;
        uint8 bit = uint8(1 << v);

        if (log_.topic0 == FILLED_T0) {
            (,,, uint256 out) = abi.decode(log_.data, (uint256, uint256, uint256, uint256));
            if (v == a.cheap) a.boughtEth = out; else a.soldUsdc = out;
            a.filledMask |= bit;
            if (a.status == Status.PENDING && a.filledMask == 3) {
                a.status = Status.DONE;
                activeArb = 0;
                emit ArbCompleted(id, a.boughtEth, a.soldUsdc);
            } else if (a.status != Status.PENDING) {
                _unwind(id, v); // late fill after the other side failed
            }
        } else if (log_.topic0 == FAILED_T0) {
            a.failedMask |= bit;
            if (a.status != Status.PENDING) return;
            uint8 other = v == 0 ? 1 : 0;
            if (a.filledMask & (1 << other) != 0) {
                _unwind(id, other);
            } else if (a.failedMask == 3) {
                a.status = Status.ABORTED;
                activeArb = 0;
                emit ArbEnded(id, uint8(Status.ABORTED));
            } else {
                a.status = Status.UNWINDING; // wait: if the other side fills later, it gets unwound
            }
        } else if (log_.topic0 == UNWOUND_T0) {
            a.status = Status.UNWOUND;
            if (activeArb == id) activeArb = 0;
            emit ArbEnded(id, uint8(Status.UNWOUND));
        }
    }

    function _maybeArb(uint256 originChainId, uint256 originTx) internal {
        if (activeArb != 0 || sqrtPrice[0] == 0 || sqrtPrice[1] == 0) return;
        if (block.timestamp < lastArbAt + cooldown) return;
        uint256 p0 = ethPriceE6(sqrtPrice[0]);
        uint256 p1 = ethPriceE6(sqrtPrice[1]);
        uint8 cheap = p0 <= p1 ? 0 : 1;
        uint256 lo = cheap == 0 ? p0 : p1;
        uint256 hi = cheap == 0 ? p1 : p0;
        if (lo == 0) return;
        uint256 gap = (hi - lo) * 10_000 / lo;
        if (gap < minGapBps) return;

        uint256 id = nextArbId++;
        Arb storage a = arbs[id];
        a.status = Status.PENDING;
        a.cheap = cheap;
        a.originTs = uint64(block.timestamp);
        a.gapBps = gap;
        activeArb = id;
        lastArbAt = block.timestamp;
        emit GapFound(id, cheap, gap, lo, hi, originChainId, originTx);

        uint8 rich = cheap == 0 ? 1 : 0;
        _send(cheap, abi.encodeWithSignature("execute(address,uint256,uint8,bool,uint256,uint256)", address(0), id, cheap, true, usdcIn, block.timestamp));
        _send(rich, abi.encodeWithSignature("execute(address,uint256,uint8,bool,uint256,uint256)", address(0), id, rich, false, wethIn, block.timestamp));
    }

    function _unwind(uint256 id, uint8 side) internal {
        Arb storage a = arbs[id];
        a.status = Status.UNWINDING;
        activeArb = id;
        bool boughtEth = side == a.cheap;
        uint256 amt = boughtEth ? a.boughtEth : a.soldUsdc;
        _send(side, abi.encodeWithSignature("unwind(address,uint256,uint8,bool,uint256)", address(0), id, side, boughtEth, amt));
        emit UnwindSent(id, side);
    }

    function _send(uint8 v, bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({ chainId: venues[v].chainId, recipient: venues[v].executor, gasLimit: gasLimit, payload: payload })
        );
    }

    // ---- owner
    function setParams(uint256 minGapBps_, uint256 usdcIn_, uint256 wethIn_, uint256 cooldown_) external {
        require(msg.sender == owner, "owner");
        (minGapBps, usdcIn, wethIn, cooldown) = (minGapBps_, usdcIn_, wethIn_, cooldown_);
    }

    function clearActive() external {
        require(msg.sender == owner, "owner");
        activeArb = 0;
    }

    function withdraw(address payable to, uint256 amount) external {
        require(msg.sender == owner, "owner");
        to.transfer(amount);
    }

    function coverDebt() external {
        _coverDebt();
    }
}
