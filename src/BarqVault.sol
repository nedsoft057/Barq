// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IERC20Min, IBarqExecutor } from "./interfaces/IBarq.sol";

/**
 * @title BarqVault
 * @notice Lets anyone fund Barq and share in what it earns. Deposit USDC, receive bqUSDC shares;
 *         the share price rises as Barq closes mispriced options across chains.
 *
 *         Barq trades on two chains, so the vault's value lives on two chains too. The Base side is read
 *         directly from the Base executor. The Unichain side is reported here by Barq itself: every time
 *         the Unichain executor's value changes, Barq relays it through a Reactive callback, so the share
 *         price always reflects both chains without a bridge or an oracle.
 *
 * @dev Withdrawals are paid from Base liquidity (vault cash plus the Base executor's cash). Capital deployed
 *      on Unichain counts toward the share price but is not instantly withdrawable on Base.
 */
contract BarqVault is AbstractPayer {
    string public constant name = "Barq Vault Share";
    string public constant symbol = "bqUSDC";
    uint8 public constant decimals = 6;

    IERC20Min public immutable usdc;
    IBarqExecutor public immutable executor;
    address public immutable owner;

    /// @notice The Barq reactive contract allowed to report the remote side. Set once.
    address public barq;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;

    /// @notice Total USDC deposited minus withdrawn, per user, for profit display.
    mapping(address => uint256) public principalOf;

    uint256 public remoteNav;
    uint256 public remoteUpdatedAt;
    bool public initialized;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Deposit(address indexed user, uint256 assets, uint256 shares, uint256 sharePrice);
    event Withdraw(address indexed user, uint256 assets, uint256 shares, uint256 sharePrice);
    event RemoteNav(uint256 value, uint256 originTs, uint256 sharePrice);
    event Initialized(uint256 shares, uint256 assets);
    event BarqSet(address barq);

    error NotOwner();
    error NotBarq(address sender);
    error AlreadySet();
    error NotInitialized();
    error ZeroAmount();
    error NotEnoughLiquidity(uint256 wanted, uint256 available);

    constructor(IPayable callbackProxy_, IERC20Min usdc_, IBarqExecutor executor_) payable AbstractPayer(callbackProxy_) {
        usdc = usdc_;
        executor = executor_;
        owner = msg.sender;
    }

    // ------------------------------------------------------------------ views

    /// @notice Everything the vault owns: idle cash here, the Base executor's NAV, and the Unichain executor's reported NAV.
    function totalAssets() public view returns (uint256) {
        return usdc.balanceOf(address(this)) + executor.nav() + remoteNav;
    }

    /// @notice Value of one whole share (1e6 units) in USDC 6dp.
    function sharePrice() public view returns (uint256) {
        if (totalSupply == 0) return 1e6;
        return (totalAssets() * 1e6) / totalSupply;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        if (totalSupply == 0) return shares;
        return (shares * totalAssets()) / totalSupply;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        if (totalSupply == 0) return assets;
        return (assets * totalSupply) / totalAssets();
    }

    /// @notice USDC that can be paid out right now on Base.
    function withdrawable() public view returns (uint256) {
        return usdc.balanceOf(address(this)) + usdc.balanceOf(address(executor));
    }

    /// @notice One call for the app: a user's shares, their value, what they put in, and the vault's state.
    function positionOf(address user)
        external
        view
        returns (uint256 shares, uint256 value, uint256 principal, uint256 price, uint256 tvl, uint256 liquid)
    {
        shares = balanceOf[user];
        value = convertToAssets(shares);
        principal = principalOf[user];
        price = sharePrice();
        tvl = totalAssets();
        liquid = withdrawable();
    }

    // ------------------------------------------------------------------ setup

    function setBarq(address barq_) external {
        if (msg.sender != owner) revert NotOwner();
        if (barq != address(0)) revert AlreadySet();
        barq = barq_;
        emit BarqSet(barq_);
    }

    /// @notice Mints the operator's shares for the capital already sitting in both executors, at 1 share = 1 USDC.
    ///         Needs one remote NAV report first, so the Unichain capital is counted.
    function initialize() external {
        if (msg.sender != owner) revert NotOwner();
        if (initialized) revert AlreadySet();
        if (remoteUpdatedAt == 0) revert NotInitialized();
        initialized = true;
        uint256 assets = totalAssets();
        _mint(owner, assets);
        principalOf[owner] += assets;
        emit Initialized(assets, assets);
    }

    // ------------------------------------------------------------------ users

    /// @notice Deposit USDC and receive shares. The USDC goes straight to the Base executor as trading capital.
    function deposit(uint256 assets) external returns (uint256 shares) {
        if (!initialized) revert NotInitialized();
        if (assets == 0) revert ZeroAmount();
        shares = convertToShares(assets);
        if (shares == 0) revert ZeroAmount();
        require(usdc.transferFrom(msg.sender, address(executor), assets), "transferFrom");
        _mint(msg.sender, shares);
        principalOf[msg.sender] += assets;
        emit Deposit(msg.sender, assets, shares, sharePrice());
    }

    /// @notice Burn shares and receive their USDC value, paid from Base liquidity.
    function withdraw(uint256 shares) external returns (uint256 assets) {
        if (shares == 0) revert ZeroAmount();
        assets = convertToAssets(shares);
        uint256 liquid = withdrawable();
        if (assets > liquid) revert NotEnoughLiquidity(assets, liquid);

        uint256 p = principalOf[msg.sender];
        uint256 portion = (p * shares) / balanceOf[msg.sender];
        principalOf[msg.sender] = p - portion;
        _burn(msg.sender, shares);

        uint256 here = usdc.balanceOf(address(this));
        if (here < assets) executor.release(address(this), assets - here);
        require(usdc.transfer(msg.sender, assets), "transfer");
        emit Withdraw(msg.sender, assets, shares, sharePrice());
    }

    // ------------------------------------------------------------------ Reactive callback

    /// @notice Barq reports the Unichain executor's NAV. Delivered by the Base callback proxy.
    function reportRemote(address rvm, uint256 value, uint256 originTs) external onlyServiceProvider {
        if (rvm != barq || rvm == address(0)) revert NotBarq(rvm);
        remoteNav = value;
        remoteUpdatedAt = block.timestamp;
        emit RemoteNav(value, originTs, sharePrice());
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ shares (non-transferable for simplicity)

    function _mint(address to, uint256 amount) internal {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }
}
