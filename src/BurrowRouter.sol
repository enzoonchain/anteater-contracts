// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// Uniswap v3 SwapRouter02 (Base: 0x2626664c2603336E57B271c5C0b26F421741e481).
interface ISwapRouter02 {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface IWETH {
    function deposit() external payable;
}

/// @title BurrowRouter — where Anteater's fees are eaten.
/// @notice Fees arrive as ETH or as a token.
///         ETH is wrapped, and every token that lands here can only leave in three ways:
///         a fixed ops cut to `ops`; a bounded credit leg swapped to USDC and sent
///         to `creditSink` (which pays for holders' credit calls);
///         and the rest swapped to ANTS and sent to the burrow `staker` wallet,
///         which max-locks it on AntSeed. The keeper picks the credit leg per eat,
///         but never above `creditMaxBps` of what is left after the ops cut.
///         Swaps only run along paths the owner approved, never without a floor.
///         Staker, ops, ops cut, credit sink, credit ceiling and tokens are immutable.
/// @dev    The staker has to be an EOA: AntSeed sellers count free-tier stake only
///         for positions whose owner signs a delegation (ecrecover, no EIP-1271),
///         so this contract cannot own the positions itself.
contract BurrowRouter is Ownable2Step {
    using SafeERC20 for IERC20;

    struct Config {
        address ants;
        address usdc;
        address weth;
        address swapRouter;
        address staker;
        address ops;
        uint16 opsBps;
        address creditSink;
        uint16 creditMaxBps;
        address owner;
        address keeper;
        bytes[] paths; // approved from the start
    }

    IERC20 public immutable ANTS;
    IERC20 public immutable USDC;
    address public immutable WETH;
    ISwapRouter02 public immutable swapRouter;
    address public immutable staker;
    address public immutable ops;
    uint16 public immutable opsBps;
    address public immutable creditSink;
    uint16 public immutable creditMaxBps;

    address public keeper;
    /// keccak256 of a Uniswap v3 packed path => swaps may use it
    mapping(bytes32 pathHash => bool) public pathOk;

    uint256 public totalAntsEaten;
    uint256 public totalCreditUsdc;

    event Eaten(address indexed tokenIn, uint256 amountIn, uint256 opsCut, uint256 antsOut);
    event Funded(address indexed tokenIn, uint256 creditIn, uint256 usdcOut);
    event Forwarded(uint256 ants);
    event KeeperSet(address keeper);
    event PathSet(bytes path, bool ok);

    error NotKeeper();
    error BadPath();
    error PathNotApproved();
    error NoFloor();
    error CreditTooLarge();
    error TooLittleUsdc();
    error NothingToEat();
    error RenounceDisabled();

    modifier onlyKeeper() {
        if (msg.sender != keeper && msg.sender != owner()) revert NotKeeper();
        _;
    }

    constructor(Config memory c) Ownable(c.owner) {
        require(
            c.ants != address(0) && c.usdc != address(0) && c.weth != address(0) && c.swapRouter != address(0)
                && c.staker != address(0) && c.ops != address(0) && c.creditSink != address(0),
            "zero"
        );
        require(c.opsBps <= 2_000, "ops cut > 20%");
        require(c.creditMaxBps <= 3_000, "credit leg > 30%");
        ANTS = IERC20(c.ants);
        USDC = IERC20(c.usdc);
        WETH = c.weth;
        swapRouter = ISwapRouter02(c.swapRouter);
        staker = c.staker;
        ops = c.ops;
        opsBps = c.opsBps;
        creditSink = c.creditSink;
        creditMaxBps = c.creditMaxBps;
        keeper = c.keeper;
        emit KeeperSet(c.keeper);
        for (uint256 i; i < c.paths.length; ++i) {
            _setPath(c.paths[i], true);
        }
    }

    /// @notice Fees paid in ETH land here; the next WETH eat wraps and uses them.
    receive() external payable {}

    /// @notice Swap a fee token to ANTS for the burrow. The path must start with
    ///         the token being eaten and end in ANTS; output always goes to `staker`.
    /// @param path        an approved Uniswap v3 packed path (token, fee, token, ... , ANTS)
    /// @param amountIn    amount of the first token to eat; 0 = everything held (for WETH, ETH included)
    /// @param minAntsOut  slippage floor for the ANTS received, never 0
    function eat(bytes calldata path, uint256 amountIn, uint256 minAntsOut)
        external
        onlyKeeper
        returns (uint256 antsOut)
    {
        (antsOut,) = _eat(path, "", amountIn, 0, minAntsOut, 0);
    }

    /// @notice Like `eat`, but first sends `creditIn` of the token (after the ops cut)
    ///         to `creditSink` as USDC: swapped along `usdcPath`, or sent as is when
    ///         the token is USDC. `creditIn` may not exceed `creditMaxBps` of what is
    ///         left after the ops cut; everything else becomes ANTS for the staker.
    function eatSplit(
        bytes calldata antsPath,
        bytes calldata usdcPath,
        uint256 amountIn,
        uint256 creditIn,
        uint256 minAntsOut,
        uint256 minUsdcOut
    ) external onlyKeeper returns (uint256 antsOut, uint256 usdcOut) {
        return _eat(antsPath, usdcPath, amountIn, creditIn, minAntsOut, minUsdcOut);
    }

    function _eat(
        bytes memory antsPath,
        bytes memory usdcPath,
        uint256 amountIn,
        uint256 creditIn,
        uint256 minAntsOut,
        uint256 minUsdcOut
    ) private returns (uint256 antsOut, uint256 usdcOut) {
        address tokenIn = _checkPath(antsPath, address(ANTS));
        if (tokenIn == WETH && address(this).balance > 0) IWETH(WETH).deposit{value: address(this).balance}();

        uint256 held = IERC20(tokenIn).balanceOf(address(this));
        if (amountIn == 0 || amountIn > held) amountIn = held;
        if (amountIn == 0) revert NothingToEat();

        uint256 cut = (amountIn * opsBps) / 10_000;
        if (cut > 0) IERC20(tokenIn).safeTransfer(ops, cut);
        uint256 rest = amountIn - cut;

        if (creditIn > 0) {
            if (creditIn > (rest * creditMaxBps) / 10_000) revert CreditTooLarge();
            usdcOut = _fund(tokenIn, usdcPath, creditIn, minUsdcOut);
            rest -= creditIn;
        }

        antsOut = _swap(antsPath, tokenIn, staker, rest, minAntsOut);
        totalAntsEaten += antsOut;
        emit Eaten(tokenIn, amountIn, cut, antsOut);
    }

    /// Credit leg: `creditIn` of `tokenIn` reaches the credit sink as USDC.
    function _fund(address tokenIn, bytes memory usdcPath, uint256 creditIn, uint256 minUsdcOut)
        private
        returns (uint256 usdcOut)
    {
        if (tokenIn == address(USDC)) {
            if (creditIn < minUsdcOut) revert TooLittleUsdc();
            IERC20(tokenIn).safeTransfer(creditSink, creditIn);
            usdcOut = creditIn;
        } else {
            if (_checkPath(usdcPath, address(USDC)) != tokenIn) revert BadPath();
            usdcOut = _swap(usdcPath, tokenIn, creditSink, creditIn, minUsdcOut);
        }
        totalCreditUsdc += usdcOut;
        emit Funded(tokenIn, creditIn, usdcOut);
    }

    function _swap(bytes memory path, address tokenIn, address to, uint256 amount, uint256 minOut) private returns (uint256) {
        if (!pathOk[keccak256(path)]) revert PathNotApproved();
        if (minOut == 0) revert NoFloor();
        IERC20(tokenIn).forceApprove(address(swapRouter), amount);
        return swapRouter.exactInput(
            ISwapRouter02.ExactInputParams({path: path, recipient: to, amountIn: amount, amountOutMinimum: minOut})
        );
    }

    /// The path's first token (what is eaten); it must end in `out` and not start there.
    function _checkPath(bytes memory path, address out) private pure returns (address tokenIn) {
        address last;
        (tokenIn, last) = _ends(path);
        if (last != out || tokenIn == out) revert BadPath();
    }

    function _ends(bytes memory path) private pure returns (address first, address last) {
        uint256 n = path.length;
        if (n < 43 || (n - 20) % 23 != 0) revert BadPath();
        assembly {
            first := shr(96, mload(add(path, 32)))
            last := shr(96, mload(add(path, add(32, sub(n, 20)))))
        }
    }

    /// @notice ANTS sent here directly (donations, rewards) goes straight to the
    ///         staker, with no ops cut. Anyone may call.
    function forward() external returns (uint256 amount) {
        amount = ANTS.balanceOf(address(this));
        if (amount == 0) revert NothingToEat();
        ANTS.safeTransfer(staker, amount);
        totalAntsEaten += amount;
        emit Forwarded(amount);
    }

    function setKeeper(address keeper_) external onlyOwner {
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    /// @notice Allow or stop a swap path. It must end in ANTS or USDC.
    function setPath(bytes calldata path, bool ok) external onlyOwner {
        _setPath(path, ok);
    }

    function _setPath(bytes memory path, bool ok) private {
        (address first, address last) = _ends(path);
        if ((last != address(ANTS) && last != address(USDC)) || first == last) revert BadPath();
        pathOk[keccak256(path)] = ok;
        emit PathSet(path, ok);
    }

    /// @dev Without an owner a lost keeper key would leave the fees here for good.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }
}
