// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";

interface IERC20S {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface IUniswapV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/**
 * @title BarqSpotExecutor
 * @notice Barq's hands on one chain, trading a real Uniswap v3 WETH/USDC pool directly (no router).
 *         Called only through the Reactive callback proxy, only by Barq. Reports every outcome as an event
 *         and never reverts on a failed swap, so Barq can react to failures.
 */
contract BarqSpotExecutor is AbstractPayer {
    uint160 internal constant MIN_SQRT_RATIO = 4295128739;
    uint160 internal constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    IUniswapV3Pool public immutable pool;
    IERC20S public immutable token0; // USDC on both chains
    IERC20S public immutable token1; // WETH
    address public immutable owner;
    address public barq;
    bool public failNext;

    event Filled(uint256 indexed arbId, uint8 indexed side, uint256 originTs, uint256 execTs, uint256 amountIn, uint256 amountOut);
    event Failed(uint256 indexed arbId, uint8 indexed side, uint256 originTs, uint256 execTs, bytes reason);
    event Unwound(uint256 indexed arbId, uint8 indexed side, bool ok, uint256 amountOut);

    error NotOwner();
    error NotBarq();
    error OnlySelf();
    error OnlyPool();

    constructor(IPayable proxy_, IUniswapV3Pool pool_) payable AbstractPayer(proxy_) {
        pool = pool_;
        token0 = IERC20S(pool_.token0());
        token1 = IERC20S(pool_.token1());
        owner = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyBarq(address rvm) {
        if (rvm != barq || rvm == address(0)) revert NotBarq();
        _;
    }

    function setBarq(address b) external onlyOwner {
        require(barq == address(0), "set");
        barq = b;
    }

    function armChaos(bool a) external onlyOwner {
        failNext = a;
    }

    /// @notice A small real swap by the operator. Barq records the pool price from it but never trades on it,
    ///         because it ignores its own executors' swaps. Used to give Barq its first price for each pool.
    function ownerSwap(bool buyEth, uint256 amountIn) external onlyOwner returns (uint256) {
        return this.doSwap(buyEth, amountIn);
    }

    function withdraw(address token, address to, uint256 amount) external onlyOwner {
        if (token == address(0)) payable(to).transfer(amount);
        else IERC20S(token).transfer(to, amount);
    }

    /// @notice One leg of an arb. buyEth = pay USDC, receive WETH. Otherwise pay WETH, receive USDC.
    function execute(address rvm, uint256 arbId, uint8 side, bool buyEth, uint256 amountIn, uint256 originTs)
        external
        onlyServiceProvider
        onlyBarq(rvm)
    {
        if (failNext) {
            failNext = false;
            emit Failed(arbId, side, originTs, block.timestamp, bytes("chaos: liquidity pulled"));
            return;
        }
        try this.doSwap(buyEth, amountIn) returns (uint256 out) {
            emit Filled(arbId, side, originTs, block.timestamp, amountIn, out);
        } catch (bytes memory reason) {
            emit Failed(arbId, side, originTs, block.timestamp, reason);
        }
    }

    /// @notice Reverses a filled leg: swaps back what that leg received.
    function unwind(address rvm, uint256 arbId, uint8 side, bool buyEth, uint256 amountIn)
        external
        onlyServiceProvider
        onlyBarq(rvm)
    {
        try this.doSwap(!buyEth, amountIn) returns (uint256 out) {
            emit Unwound(arbId, side, true, out);
        } catch {
            emit Unwound(arbId, side, false, 0);
        }
    }

    function doSwap(bool buyEth, uint256 amountIn) external returns (uint256 out) {
        if (msg.sender != address(this)) revert OnlySelf();
        // token0 = USDC, token1 = WETH. Buying ETH means paying token0: zeroForOne.
        (int256 a0, int256 a1) =
            pool.swap(address(this), buyEth, int256(amountIn), buyEth ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, "");
        out = uint256(-(buyEth ? a1 : a0));
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        if (msg.sender != address(pool)) revert OnlyPool();
        if (amount0Delta > 0) token0.transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) token1.transfer(msg.sender, uint256(amount1Delta));
    }

    function coverDebt() external {
        _coverDebt();
    }
}
