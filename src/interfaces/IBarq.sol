// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice One option trade inside an arbitrage. Shared by the reactive brain and the executors.
struct Leg {
    uint8 expiry;  // expiry index (0 = near, 1 = far)
    uint8 strike;  // strike index (0..3, ascending)
    bool isBuy;    // true = buy from pool, false = sell to pool
    uint64 qty;    // whole option units
    uint256 limit; // max premium for buys, min premium for sells (USDC, 6 decimals)
}

interface IERC20Min {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface IBarqPool {
    function buy(uint8 e, uint8 k, uint256 qty, uint256 maxPremium) external returns (uint256 premium);
    function sell(uint8 e, uint8 k, uint256 qty, uint256 minPremium) external returns (uint256 premium);
    function premiumOf(uint8 e, uint8 k) external view returns (uint256);
    function usdc() external view returns (IERC20Min);
    function cap() external view returns (uint256);
    function strikes(uint256 i) external view returns (uint256);
    function settled(uint256 e) external view returns (bool);
    function settlePrice(uint256 e) external view returns (uint256);
    function longOf(address who, uint8 e, uint8 k) external view returns (uint256);
    function shortOf(address who, uint8 e, uint8 k) external view returns (uint256);
}

interface IBarqExecutor {
    function nav() external view returns (uint256);
    function release(address to, uint256 amount) external;
}
