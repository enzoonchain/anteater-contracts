// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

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

/// @title BurrowRouter — where Anteater's fees are eaten.
/// @notice Every token that lands here can only leave in three ways:
///         a fixed ops cut to `ops`; a bounded credit leg swapped to USDC and sent
///         to `creditSink` (the AntSeed buyer that pays for holders' credit calls);
///         and the rest swapped to ANTS and sent to the burrow `staker` wallet,
///         which max-locks it on AntSeed. The keeper picks the credit leg per eat,
///         but never above `creditMaxBps` of what is left after the ops cut.
///         Staker, ops, ops cut, credit sink, credit ceiling and tokens are immutable.
/// @dev    The staker has to be an EOA: AntSeed sellers count free-tier stake only
///         for positions whose owner signs a delegation (ecrecover, no EIP-1271),
///         so this contract cannot own the positions itself.
contract BurrowRouter {
    IERC20 public immutable ANTS;
    IERC20 public immutable USDC;
    ISwapRouter02 public immutable swapRouter;
    address public immutable staker;
    address public immutable ops;
    uint16 public immutable opsBps;
    address public immutable creditSink;
    uint16 public immutable creditMaxBps;

    address public owner;
    address public keeper;

    uint256 public totalAntsEaten;
    uint256 public totalCreditUsdc;

    event Eaten(address indexed tokenIn, uint256 amountIn, uint256 opsCut, uint256 antsOut);
    event Funded(address indexed tokenIn, uint256 creditIn, uint256 usdcOut);
    event Forwarded(uint256 ants);
    event KeeperSet(address keeper);
    event OwnerSet(address owner);

    error NotKeeper();
    error NotOwner();
    error BadPath();
    error CreditTooLarge();
    error NothingToEat();
    error TransferFailed();

    modifier onlyKeeper() {
        if (msg.sender != keeper && msg.sender != owner) revert NotKeeper();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address ants,
        address usdc,
        address swapRouter_,
        address staker_,
        address ops_,
        uint16 opsBps_,
        address creditSink_,
        uint16 creditMaxBps_,
        address keeper_
    ) {
        require(
            ants != address(0) && usdc != address(0) && swapRouter_ != address(0) && staker_ != address(0)
                && ops_ != address(0) && creditSink_ != address(0),
            "zero"
        );
        require(opsBps_ <= 2_000, "ops cut > 20%");
        require(creditMaxBps_ <= 3_000, "credit leg > 30%");
        ANTS = IERC20(ants);
        USDC = IERC20(usdc);
        swapRouter = ISwapRouter02(swapRouter_);
        staker = staker_;
        ops = ops_;
        opsBps = opsBps_;
        creditSink = creditSink_;
        creditMaxBps = creditMaxBps_;
        owner = msg.sender;
        keeper = keeper_;
        emit OwnerSet(msg.sender);
        emit KeeperSet(keeper_);
    }

    /// @notice Swap a fee token to ANTS for the burrow. The path must start with
    ///         the token being eaten and end in ANTS; output always goes to `staker`.
    /// @param path        Uniswap v3 packed path (token, fee, token, ... , ANTS)
    /// @param amountIn    amount of the first token to eat; 0 = everything held
    /// @param minAntsOut  slippage floor for the ANTS received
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
        bytes calldata antsPath,
        bytes memory usdcPath,
        uint256 amountIn,
        uint256 creditIn,
        uint256 minAntsOut,
        uint256 minUsdcOut
    ) private returns (uint256 antsOut, uint256 usdcOut) {
        address tokenIn = _checkPath(antsPath, address(ANTS));

        uint256 held = IERC20(tokenIn).balanceOf(address(this));
        if (amountIn == 0 || amountIn > held) amountIn = held;
        if (amountIn == 0) revert NothingToEat();

        uint256 cut = (amountIn * opsBps) / 10_000;
        if (cut > 0) _transfer(tokenIn, ops, cut);
        uint256 rest = amountIn - cut;

        if (creditIn > 0) {
            if (creditIn > (rest * creditMaxBps) / 10_000) revert CreditTooLarge();
            usdcOut = _fund(tokenIn, usdcPath, creditIn, minUsdcOut);
            rest -= creditIn;
        }

        antsOut = _buyAnts(antsPath, tokenIn, rest, minAntsOut);
        emit Eaten(tokenIn, amountIn, cut, antsOut);
    }

    function _buyAnts(bytes calldata path, address tokenIn, uint256 amount, uint256 minOut) private returns (uint256 out) {
        _approve(tokenIn, address(swapRouter), amount);
        out = swapRouter.exactInput(
            ISwapRouter02.ExactInputParams({path: path, recipient: staker, amountIn: amount, amountOutMinimum: minOut})
        );
        totalAntsEaten += out;
    }

    /// Credit leg: `creditIn` of `tokenIn` reaches the credit sink as USDC.
    function _fund(address tokenIn, bytes memory usdcPath, uint256 creditIn, uint256 minUsdcOut)
        private
        returns (uint256 usdcOut)
    {
        if (tokenIn == address(USDC)) {
            _transfer(tokenIn, creditSink, creditIn);
            usdcOut = creditIn;
        } else {
            if (_checkPathMem(usdcPath, address(USDC)) != tokenIn) revert BadPath();
            _approve(tokenIn, address(swapRouter), creditIn);
            usdcOut = swapRouter.exactInput(
                ISwapRouter02.ExactInputParams({
                    path: usdcPath, recipient: creditSink, amountIn: creditIn, amountOutMinimum: minUsdcOut
                })
            );
        }
        if (usdcOut < minUsdcOut) revert CreditTooLarge();
        totalCreditUsdc += usdcOut;
        emit Funded(tokenIn, creditIn, usdcOut);
    }

    /// The path's first token (what is eaten); it must end in `out` and not start there.
    function _checkPath(bytes calldata path, address out) private pure returns (address tokenIn) {
        if (path.length < 43 || (path.length - 20) % 23 != 0) revert BadPath();
        tokenIn = address(bytes20(path[:20]));
        if (address(bytes20(path[path.length - 20:])) != out || tokenIn == out) revert BadPath();
    }

    function _checkPathMem(bytes memory path, address out) private pure returns (address tokenIn) {
        uint256 n = path.length;
        if (n < 43 || (n - 20) % 23 != 0) revert BadPath();
        address last;
        assembly {
            tokenIn := shr(96, mload(add(path, 32)))
            last := shr(96, mload(add(path, add(32, sub(n, 20)))))
        }
        if (last != out || tokenIn == out) revert BadPath();
    }

    /// @notice ANTS sent here directly (donations, rewards) goes straight to the
    ///         staker, with no ops cut. Anyone may call.
    function forward() external returns (uint256 amount) {
        amount = ANTS.balanceOf(address(this));
        if (amount == 0) revert NothingToEat();
        _transfer(address(ANTS), staker, amount);
        totalAntsEaten += amount;
        emit Forwarded(amount);
    }

    function setKeeper(address keeper_) external onlyOwner {
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function setOwner(address owner_) external onlyOwner {
        require(owner_ != address(0), "zero");
        owner = owner_;
        emit OwnerSet(owner_);
    }

    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _approve(address token, address spender, uint256 amount) private {
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
