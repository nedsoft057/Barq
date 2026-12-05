// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IERC20Min } from "./interfaces/IBarq.sol";

/**
 * @title BarqPool
 * @notice A minimal options AMM used to simulate one venue of a fragmented options market.
 *         It quotes cash-settled calls on a tokenized stock across 2 expiries x 4 strikes.
 *         The pool is the counterparty to every trade. Each trade moves the quoted premium
 *         by a fixed price impact, so arbitrage closes the gaps it trades against.
 * @dev Calls are fully collateralized in USDC: a writer locks `cap` per unit and the payoff is
 *      min(max(S - K, 0), cap). With cap far above any realistic move this behaves like a plain call.
 */
contract BarqPool {
    uint8 public constant N_EXPIRIES = 2;
    uint8 public constant N_STRIKES = 4;

    IERC20Min public immutable usdc;
    address public owner;
    string public venue;

    uint256 public spot;                 // underlying reference price, USDC 6dp
    uint256 public immutable cap;        // collateral per written unit, USDC 6dp
    uint256 public impactBps;            // premium move per unit traded, in bps
    uint64[N_EXPIRIES] public expiries;  // unix timestamps
    uint256[N_STRIKES] public strikes;   // USDC 6dp, ascending

    uint256[N_STRIKES][N_EXPIRIES] internal _premium; // [expiry][strike], USDC 6dp per unit

    mapping(address => mapping(uint8 => mapping(uint8 => uint256))) public longOf;
    mapping(address => mapping(uint8 => mapping(uint8 => uint256))) public shortOf;

    bool[N_EXPIRIES] public settled;
    uint256[N_EXPIRIES] public settlePrice;

    event Quote(uint8 indexed expiry, uint8 indexed strike, uint256 premium, uint256 timestamp);
    event Traded(
        address indexed trader,
        uint8 indexed expiry,
        uint8 indexed strike,
        bool isBuy,
        uint256 qty,
        uint256 premium,
        uint256 newPremium
    );
    event Spot(uint256 price, uint256 timestamp);
    event Settled(uint8 indexed expiry, uint256 price);
    event Claimed(address indexed holder, uint8 indexed expiry, uint8 indexed strike, uint256 amount);

    error NotOwner();
    error BadIndex();
    error Slippage(uint256 premium, uint256 limit);
    error AlreadySettled();
    error NotSettled();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier valid(uint8 e, uint8 k) {
        if (e >= N_EXPIRIES || k >= N_STRIKES) revert BadIndex();
        _;
    }

    constructor(
        IERC20Min usdc_,
        string memory venue_,
        uint256 spot_,
        uint256 cap_,
        uint256 impactBps_,
        uint64[N_EXPIRIES] memory expiries_,
        uint256[N_STRIKES] memory strikes_
    ) {
        usdc = usdc_;
        owner = msg.sender;
        venue = venue_;
        spot = spot_;
        cap = cap_;
        impactBps = impactBps_;
        expiries = expiries_;
        strikes = strikes_;
    }

    // ------------------------------------------------------------------ views

    function premiumOf(uint8 e, uint8 k) external view valid(e, k) returns (uint256) {
        return _premium[e][k];
    }

    function surface() external view returns (uint256[N_STRIKES][N_EXPIRIES] memory) {
        return _premium;
    }

    function config()
        external
        view
        returns (uint256 spot_, uint256 cap_, uint256 impact_, uint64[N_EXPIRIES] memory exp_, uint256[N_STRIKES] memory k_)
    {
        return (spot, cap, impactBps, expiries, strikes);
    }

    // ------------------------------------------------------------------ market maker controls

    /// @notice Sets one quote. Stands in for organic flow moving this venue's prices.
    function setQuote(uint8 e, uint8 k, uint256 premium) external onlyOwner valid(e, k) {
        _premium[e][k] = premium;
        emit Quote(e, k, premium, block.timestamp);
    }

    /// @notice Sets the whole surface at once, row-major: [e0k0, e0k1, e0k2, e0k3, e1k0, ...].
    function setSurface(uint256[8] calldata p) external onlyOwner {
        for (uint8 e = 0; e < N_EXPIRIES; e++) {
            for (uint8 k = 0; k < N_STRIKES; k++) {
                uint256 v = p[e * N_STRIKES + k];
                _premium[e][k] = v;
                emit Quote(e, k, v, block.timestamp);
            }
        }
    }

    function setSpot(uint256 s) external onlyOwner {
        spot = s;
        emit Spot(s, block.timestamp);
    }

    function setImpact(uint256 bps) external onlyOwner {
        impactBps = bps;
    }

    function transferOwnership(address to) external onlyOwner {
        owner = to;
    }

    // ------------------------------------------------------------------ trading

    /// @notice Buy `qty` calls. Closes any short the caller holds first, releasing its collateral.
    function buy(uint8 e, uint8 k, uint256 qty, uint256 maxPremium) external valid(e, k) returns (uint256 p) {
        if (settled[e]) revert AlreadySettled();
        p = _premium[e][k];
        if (p > maxPremium) revert Slippage(p, maxPremium);

        uint256 held = shortOf[msg.sender][e][k];
        uint256 close = held < qty ? held : qty;
        uint256 open = qty - close;

        uint256 pay = p * qty;
        uint256 release = cap * close;
        if (release >= pay) {
            if (release > pay) _out(msg.sender, release - pay);
        } else {
            _in(msg.sender, pay - release);
        }

        shortOf[msg.sender][e][k] = held - close;
        longOf[msg.sender][e][k] += open;

        uint256 np = p + (p * impactBps * qty) / 10_000;
        _premium[e][k] = np;
        emit Traded(msg.sender, e, k, true, qty, p, np);
        emit Quote(e, k, np, block.timestamp);
    }

    /// @notice Sell `qty` calls. Closes any long the caller holds first; the rest is written against collateral.
    function sell(uint8 e, uint8 k, uint256 qty, uint256 minPremium) external valid(e, k) returns (uint256 p) {
        if (settled[e]) revert AlreadySettled();
        p = _premium[e][k];
        if (p < minPremium) revert Slippage(p, minPremium);

        uint256 held = longOf[msg.sender][e][k];
        uint256 close = held < qty ? held : qty;
        uint256 open = qty - close;

        uint256 receive_ = p * qty;
        uint256 collateral = cap * open;
        if (collateral >= receive_) {
            if (collateral > receive_) _in(msg.sender, collateral - receive_);
        } else {
            _out(msg.sender, receive_ - collateral);
        }

        longOf[msg.sender][e][k] = held - close;
        shortOf[msg.sender][e][k] += open;

        uint256 drop = (p * impactBps * qty) / 10_000;
        uint256 np = drop >= p ? 1 : p - drop;
        _premium[e][k] = np;
        emit Traded(msg.sender, e, k, false, qty, p, np);
        emit Quote(e, k, np, block.timestamp);
    }

    // ------------------------------------------------------------------ settlement

    function settle(uint8 e, uint256 price) external onlyOwner {
        if (e >= N_EXPIRIES) revert BadIndex();
        if (settled[e]) revert AlreadySettled();
        settled[e] = true;
        settlePrice[e] = price;
        emit Settled(e, price);
    }

    /// @notice Pays out a holder's long and short positions for one series. Anyone can trigger it.
    function claim(address holder, uint8 e, uint8 k) external valid(e, k) returns (uint256 amount) {
        if (!settled[e]) revert NotSettled();
        uint256 payoff = settlePrice[e] > strikes[k] ? settlePrice[e] - strikes[k] : 0;
        if (payoff > cap) payoff = cap;

        uint256 l = longOf[holder][e][k];
        uint256 s = shortOf[holder][e][k];
        longOf[holder][e][k] = 0;
        shortOf[holder][e][k] = 0;

        amount = l * payoff + s * (cap - payoff);
        if (amount > 0) _out(holder, amount);
        emit Claimed(holder, e, k, amount);
    }

    // ------------------------------------------------------------------ internals

    function _in(address from, uint256 amount) internal {
        require(usdc.transferFrom(from, address(this), amount), "transferFrom");
    }

    function _out(address to, uint256 amount) internal {
        require(usdc.transfer(to, amount), "transfer");
    }
}
