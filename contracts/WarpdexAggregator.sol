// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
 * __        __              ____  _____ __  __
 * \ \      / /_ _ _ __ _ __|  _ \| ____|\ \/ /
 *  \ \ /\ / / _` | '__| '_ \ | | |  _|   \  /
 *   \ V  V / (_| | |  | |_) | |_| | |___  /  \
 *    \_/\_/ \__,_|_|  | .__/|____/|_____|/_/\_\
 *                     |_|
 *   WarpDEX Non-Custodial Multi-DEX Aggregator (#4663)
 *   Website: https://wardex.site
 */

interface IWETH9 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface IUniswapV2Router02 {
    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable;

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

/**
 * @title WarpdexAggregator
 * @notice Modular non-custodial multi-DEX aggregator for Robinhood Mainnet (#4663).
 *         Supports Pons Bonding Curve, Uniswap V2, Uniswap V3 (Single-Hop & Multi-Hop via USDG/Stocks/ETH),
 *         and an owner-extensible `approvedRouters` registry for Uniswap V4, UniversalRouter, Ramses,
 *         Topaz, Meta Aggregators, and future DEX routers without redeploying the contract.
 */
contract WarpdexAggregator {
    uint16 public constant MAX_FEE_BPS = 100; // Hard cap: 1.00% maximum protocol fee
    uint16 public constant BPS_DENOMINATOR = 10_000;

    bytes4 private constant PONS_BUY_SELECTOR = 0x59a87bc1;
    bytes4 private constant PONS_SELL_SELECTOR = 0xd04c6983;

    uint256 private constant _UNLOCKED = 1;
    uint256 private constant _LOCKED = 2;

    address public immutable weth;
    address public immutable v3Router02;
    address public immutable ponsFactory;

    address public owner;
    address public pendingOwner;
    address public treasury;
    uint16 public feeBps;
    uint256 public accruedFees;
    bool public paused;
    bool public strictCurveAllowlist;

    mapping(address => bool) public approvedCurves;
    mapping(address => bool) public approvedRouters;
    mapping(address => uint256) public accruedTokenFees;
    address[] private _feeTokens;
    mapping(address => bool) private _isTrackedFeeToken;
    uint256 private _lock = _UNLOCKED;

    event SnipeSwapExecuted(
        bytes32 indexed venue,
        address indexed user,
        address indexed targetOrToken,
        address recipient,
        uint256 grossAmount,
        uint256 feeAmount,
        uint256 netAmount
    );
    event FeesWithdrawn(address indexed to, uint256 amount, uint256 remainingAccrued);
    event TokenFeesWithdrawn(address indexed token, address indexed to, uint256 amount, uint256 remainingAccrued);
    event TokenRescued(address indexed token, address indexed to, uint256 amount);
    event FeeUpdated(uint16 oldFeeBps, uint16 newFeeBps);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event CurveAllowlistToggled(bool strict);
    event CurveApprovalUpdated(address indexed curve, bool approved);
    event RouterApprovalUpdated(address indexed router, bool approved);
    event PausedStateChanged(bool paused);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error OnlyOwner();
    error OnlyPendingOwner();
    error ReentrancyBlocked();
    error ContractPaused();
    error InvalidAddress();
    error InvalidToken();
    error InvalidPath();
    error CurveNotApproved();
    error RouterNotApproved();
    error FeeTooHigh();
    error ZeroAmount();
    error NotAContract();
    error DeadlineExpired();
    error TransferFailed();
    error ExternalSwapFailed();
    error InsufficientEthOutput();
    error InsufficientOutputAmount();
    error InsufficientAccruedFees();
    error InsufficientAccruedTokenFees();
    error InsufficientExcessTokens();
    error UnexpectedEth();
    error InvariantViolation();

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert ContractPaused();
        _;
    }

    modifier nonReentrant() {
        if (_lock != _UNLOCKED) revert ReentrancyBlocked();
        _lock = _LOCKED;
        _;
        _lock = _UNLOCKED;
    }

    constructor(
        address _weth,
        address _v3Router02,
        address _ponsFactory,
        address _treasury,
        uint16 _feeBps,
        address[] memory _initialApprovedRouters
    ) {
        if (
            _weth == address(0) ||
            _v3Router02 == address(0) ||
            _ponsFactory == address(0) ||
            _treasury == address(0)
        ) {
            revert InvalidAddress();
        }
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();

        weth = _weth;
        v3Router02 = _v3Router02;
        ponsFactory = _ponsFactory;
        owner = msg.sender;
        treasury = _treasury;
        feeBps = _feeBps;

        // Approve default V3 router and any extra routers (e.g. UniversalRouter, MetaRouter, V2, Ramses)
        approvedRouters[_v3Router02] = true;
        emit RouterApprovalUpdated(_v3Router02, true);
        for (uint256 i = 0; i < _initialApprovedRouters.length; i++) {
            address r = _initialApprovedRouters[i];
            if (r != address(0) && !approvedRouters[r]) {
                approvedRouters[r] = true;
                emit RouterApprovalUpdated(r, true);
            }
        }

        emit OwnershipTransferred(address(0), msg.sender);
        emit TreasuryUpdated(address(0), _treasury);
        emit FeeUpdated(0, _feeBps);
    }

    receive() external payable {
        if (msg.sender != weth && _lock != _LOCKED) revert UnexpectedEth();
    }

    // -------------------------------------------------------------------------
    // 1. PONS BONDING CURVE (Pre-migration)
    // -------------------------------------------------------------------------

    function buyPonsWithFee(
        address curve,
        uint256 minTokensOut,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (msg.value == 0) revert ZeroAmount();
        if (recipient == address(0) || curve == address(0)) revert InvalidAddress();
        if (curve == weth || curve == address(this) || approvedRouters[curve]) revert InvalidAddress();
        if (strictCurveAllowlist && !approvedCurves[curve]) revert CurveNotApproved();
        if (curve.code.length == 0) revert NotAContract();

        uint256 fee = (msg.value * feeBps) / BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        if (fee > 0) accruedFees += fee;

        bytes memory payload = abi.encodeWithSelector(PONS_BUY_SELECTOR, netEth, minTokensOut, recipient);
        (bool ok, ) = curve.call{value: netEth}(payload);
        if (!ok) revert ExternalSwapFailed();

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted("PONS_BUY", msg.sender, curve, recipient, msg.value, fee, netEth);
    }

    function sellPonsWithFee(
        address curve,
        address tokenIn,
        uint256 tokenAmountIn,
        uint256 minEthOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 netEth) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (curve == address(0) || tokenIn == address(0) || recipient == address(0)) revert InvalidAddress();
        if (tokenIn == weth || tokenIn == address(this)) revert InvalidToken();
        if (strictCurveAllowlist && !approvedCurves[curve]) revert CurveNotApproved();
        if (curve.code.length == 0 || tokenIn.code.length == 0) revert NotAContract();

        uint256 actualTokenIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        _safeApprove(tokenIn, curve, actualTokenIn);

        uint256 ethBefore = address(this).balance;
        (bool ok, ) = curve.call(abi.encodeWithSelector(PONS_SELL_SELECTOR, actualTokenIn, 0, address(this)));
        if (!ok) revert ExternalSwapFailed();
        _safeApprove(tokenIn, curve, 0);

        uint256 ethAfter = address(this).balance;
        if (ethAfter < ethBefore) revert InvariantViolation();
        netEth = _settleEthOut(ethAfter - ethBefore, minEthOut, recipient, "PONS_SELL", curve);
    }

    // -------------------------------------------------------------------------
    // 2. UNISWAP V2 & FORKS (Single-hop & Multi-hop via USDG / TSLA / NVDA)
    // -------------------------------------------------------------------------

    function buyV2WithFee(
        address router,
        address[] calldata path,
        uint256 amountOutMinimum,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (msg.value == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (recipient == address(0)) revert InvalidAddress();
        if (path.length < 2 || path[0] != weth || path[path.length - 1] == weth) revert InvalidPath();

        uint256 fee = (msg.value * feeBps) / BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        if (fee > 0) accruedFees += fee;

        IUniswapV2Router02(router).swapExactETHForTokensSupportingFeeOnTransferTokens{value: netEth}(
            amountOutMinimum,
            path,
            recipient,
            deadline
        );

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted("V2_BUY", msg.sender, path[path.length - 1], recipient, msg.value, fee, netEth);
    }

    function sellV2WithFee(
        address router,
        address[] calldata path,
        uint256 tokenAmountIn,
        uint256 minEthOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 netEth) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (recipient == address(0)) revert InvalidAddress();
        if (path.length < 2 || path[path.length - 1] != weth || path[0] == weth || path[0] == address(this)) {
            revert InvalidPath();
        }
        if (path[0].code.length == 0) revert NotAContract();

        address tokenIn = path[0];
        uint256 actualTokenIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        _safeApprove(tokenIn, router, actualTokenIn);

        uint256 ethBefore = address(this).balance;
        IUniswapV2Router02(router).swapExactTokensForETHSupportingFeeOnTransferTokens(
            actualTokenIn,
            0,
            path,
            address(this),
            deadline
        );
        _safeApprove(tokenIn, router, 0);

        uint256 ethAfter = address(this).balance;
        if (ethAfter < ethBefore) revert InvariantViolation();
        netEth = _settleEthOut(ethAfter - ethBefore, minEthOut, recipient, "V2_SELL", tokenIn);
    }

    // -------------------------------------------------------------------------
    // 3. UNISWAP V3 / TOPAZ V3 / RAMSES V3 (Single-Hop & Multi-Hop USDG/Stocks)
    // -------------------------------------------------------------------------

    function buyV3WithFee(
        address router,
        address tokenOut,
        uint24 poolFee,
        uint256 amountOutMinimum,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (msg.value == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (tokenOut == address(0) || recipient == address(0)) revert InvalidAddress();
        if (tokenOut == weth) revert InvalidToken();

        uint256 fee = (msg.value * feeBps) / BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        if (fee > 0) accruedFees += fee;

        IWETH9(weth).deposit{value: netEth}();
        _ensureWethAllowance(router, netEth);

        amountOut = ISwapRouter02(router).exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: weth,
                tokenOut: tokenOut,
                fee: poolFee,
                recipient: recipient,
                amountIn: netEth,
                amountOutMinimum: amountOutMinimum,
                sqrtPriceLimitX96: 0
            })
        );

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted("V3_BUY", msg.sender, tokenOut, recipient, msg.value, fee, netEth);
    }

    /**
     * @notice Multi-hop V3 buy supporting pairs routed through USDG, TSLA, NVDA, etc.
     *         Caller supplies encoded Uniswap V3 path beginning with WETH.
     */
    function buyV3MultiHopWithFee(
        address router,
        bytes calldata path,
        address tokenOut,
        uint256 amountOutMinimum,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (msg.value == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (tokenOut == address(0) || recipient == address(0)) revert InvalidAddress();
        if (path.length < 43) revert InvalidPath(); // min V3 1-hop = 20+3+20 bytes
        if (address(bytes20(path[0:20])) != weth) revert InvalidPath();

        uint256 fee = (msg.value * feeBps) / BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        if (fee > 0) accruedFees += fee;

        IWETH9(weth).deposit{value: netEth}();
        _ensureWethAllowance(router, netEth);

        amountOut = ISwapRouter02(router).exactInput(
            ISwapRouter02.ExactInputParams({
                path: path,
                recipient: recipient,
                amountIn: netEth,
                amountOutMinimum: amountOutMinimum
            })
        );

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted("V3_MULTI_BUY", msg.sender, tokenOut, recipient, msg.value, fee, netEth);
    }

    function sellV3WithFee(
        address router,
        address tokenIn,
        uint24 poolFee,
        uint256 tokenAmountIn,
        uint256 minEthOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 netEth) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (tokenIn == address(0) || recipient == address(0)) revert InvalidAddress();
        if (tokenIn == weth || tokenIn == address(this)) revert InvalidToken();
        if (tokenIn.code.length == 0) revert NotAContract();

        uint256 actualTokenIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        _safeApprove(tokenIn, router, actualTokenIn);

        uint256 wethBefore = _erc20BalanceOf(weth, address(this));
        ISwapRouter02(router).exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: weth,
                fee: poolFee,
                recipient: address(this),
                amountIn: actualTokenIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
        _safeApprove(tokenIn, router, 0);

        uint256 wethReceived = _erc20BalanceOf(weth, address(this)) - wethBefore;
        if (wethReceived == 0) revert InsufficientEthOutput();
        IWETH9(weth).withdraw(wethReceived);

        netEth = _settleEthOut(wethReceived, minEthOut, recipient, "V3_SELL", tokenIn);
    }

    /**
     * @notice Multi-hop V3 sell supporting pairs routed through USDG / TSLA / NVDA back to WETH.
     *         Path must start with tokenIn and terminate at WETH.
     */
    function sellV3MultiHopWithFee(
        address router,
        address tokenIn,
        bytes calldata path,
        uint256 tokenAmountIn,
        uint256 minEthOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 netEth) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (tokenIn == address(0) || recipient == address(0)) revert InvalidAddress();
        if (tokenIn == weth || tokenIn == address(this)) revert InvalidToken();
        if (path.length < 43) revert InvalidPath();
        if (address(bytes20(path[0:20])) != tokenIn || address(bytes20(path[path.length - 20:])) != weth) {
            revert InvalidPath();
        }
        if (tokenIn.code.length == 0) revert NotAContract();

        uint256 actualTokenIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        _safeApprove(tokenIn, router, actualTokenIn);

        uint256 wethBefore = _erc20BalanceOf(weth, address(this));
        ISwapRouter02(router).exactInput(
            ISwapRouter02.ExactInputParams({
                path: path,
                recipient: address(this),
                amountIn: actualTokenIn,
                amountOutMinimum: 0
            })
        );
        _safeApprove(tokenIn, router, 0);

        uint256 wethReceived = _erc20BalanceOf(weth, address(this)) - wethBefore;
        if (wethReceived == 0) revert InsufficientEthOutput();
        IWETH9(weth).withdraw(wethReceived);

        netEth = _settleEthOut(wethReceived, minEthOut, recipient, "V3_MULTI_SELL", tokenIn);
    }

    // -------------------------------------------------------------------------
    // 4. UNIVERSAL / V4 / META AGGREGATOR / FUTURE ROUTERS (No Redeploy Needed)
    // -------------------------------------------------------------------------

    /**
     * @notice Forward net ETH swap calldata to ANY owner-approved router (Uniswap V4 UniversalRouter,
     *         Kyber MetaRouter, PancakeSwap Infinity, Ekubo, etc.) after deducting protocol fee.
     *         Calldata should size amountIn == msg.value * (10000 - feeBps) / 10000.
     */
    function executeApprovedEthSwap(
        address router,
        address targetToken,
        bytes calldata swapCalldata,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (msg.value == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (router.code.length == 0) revert NotAContract();

        uint256 fee = (msg.value * feeBps) / BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        if (fee > 0) accruedFees += fee;

        (bool ok, ) = router.call{value: netEth}(swapCalldata);
        if (!ok) revert ExternalSwapFailed();

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted("APPROVED_ETH_SWAP", msg.sender, targetToken, msg.sender, msg.value, fee, netEth);
    }

    /**
     * @notice Forward ERC20 sell calldata to ANY owner-approved router (V4/UniversalRouter/MetaRouter),
     *         unwrapping WETH if router returned WETH instead of native ETH, then split fee cleanly.
     */
    function executeApprovedTokenSell(
        address router,
        address tokenIn,
        uint256 tokenAmountIn,
        bytes calldata swapCalldata,
        uint256 minEthOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 netEth) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (tokenIn == address(0) || recipient == address(0)) revert InvalidAddress();
        if (tokenIn == weth || tokenIn == address(this)) revert InvalidToken();
        if (router.code.length == 0 || tokenIn.code.length == 0) revert NotAContract();

        uint256 actualTokenIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        _safeApprove(tokenIn, router, actualTokenIn);

        uint256 ethBefore = address(this).balance;
        uint256 wethBefore = _erc20BalanceOf(weth, address(this));

        (bool ok, ) = router.call(swapCalldata);
        if (!ok) revert ExternalSwapFailed();
        _safeApprove(tokenIn, router, 0);

        uint256 wethAfter = _erc20BalanceOf(weth, address(this));
        if (wethAfter > wethBefore) {
            IWETH9(weth).withdraw(wethAfter - wethBefore);
        }

        uint256 ethAfter = address(this).balance;
        if (ethAfter < ethBefore) revert InvariantViolation();
        netEth = _settleEthOut(ethAfter - ethBefore, minEthOut, recipient, "APPROVED_TOK_SELL", tokenIn);
    }

    // -------------------------------------------------------------------------
    // 5. UNIVERSAL ERC20 -> ERC20 (USDG <-> Tokens / Stocks / MetaRouter / V2 / V3)
    // -------------------------------------------------------------------------

    /**
     * @notice Universal ERC20-to-ERC20 V2 swap (e.g. USDG -> Token/Stock or Token -> USDG).
     *         Set feeOnOutput=false when paying with USDG (collects USDG input fee),
     *         or feeOnOutput=true when selling to USDG (collects USDG output fee).
     */
    function swapV2TokenToTokenWithFee(
        address router,
        address[] calldata path,
        uint256 tokenAmountIn,
        uint256 minAmountOut,
        address recipient,
        bool feeOnOutput,
        uint256 deadline
    ) external nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (recipient == address(0)) revert InvalidAddress();
        if (path.length < 2) revert InvalidPath();

        address tokenIn = path[0];
        address tokenOut = path[path.length - 1];
        _validateTokenPair(tokenIn, tokenOut);

        (uint256 grossIn, uint256 feeIn, uint256 swapIn) =
            _prepareTokenInForSwap(tokenIn, router, tokenAmountIn, feeOnOutput);

        if (feeOnOutput) {
            uint256 outBefore = _erc20BalanceOf(tokenOut, address(this));
            IUniswapV2Router02(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(
                swapIn,
                0,
                path,
                address(this),
                deadline
            );
            _safeApprove(tokenIn, router, 0);
            uint256 outAfter = _erc20BalanceOf(tokenOut, address(this));
            if (outAfter < outBefore) revert InvariantViolation();
            _settleTokenOut(tokenOut, outAfter - outBefore, minAmountOut, recipient, "V2_TOK_OUT");
        } else {
            IUniswapV2Router02(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(
                swapIn,
                minAmountOut,
                path,
                recipient,
                deadline
            );
            _safeApprove(tokenIn, router, 0);
            if (_erc20BalanceOf(tokenIn, address(this)) < accruedTokenFees[tokenIn]) revert InvariantViolation();
            emit SnipeSwapExecuted("V2_TOK_IN", msg.sender, tokenIn, recipient, grossIn, feeIn, swapIn);
        }
    }

    /**
     * @notice Universal ERC20-to-ERC20 V3 multi-hop swap (e.g. USDG -> WETH -> NVDA or NVDA -> USDG).
     */
    function swapV3TokenToTokenWithFee(
        address router,
        bytes calldata path,
        uint256 tokenAmountIn,
        uint256 minAmountOut,
        address recipient,
        bool feeOnOutput,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (recipient == address(0)) revert InvalidAddress();
        if (path.length < 43) revert InvalidPath();

        address tokenIn = address(bytes20(path[0:20]));
        address tokenOut = address(bytes20(path[path.length - 20:]));
        _validateTokenPair(tokenIn, tokenOut);

        (uint256 grossIn, uint256 feeIn, uint256 swapIn) =
            _prepareTokenInForSwap(tokenIn, router, tokenAmountIn, feeOnOutput);

        if (feeOnOutput) {
            uint256 outBefore = _erc20BalanceOf(tokenOut, address(this));
            ISwapRouter02(router).exactInput(
                ISwapRouter02.ExactInputParams({
                    path: path,
                    recipient: address(this),
                    amountIn: swapIn,
                    amountOutMinimum: 0
                })
            );
            _safeApprove(tokenIn, router, 0);
            uint256 outAfter = _erc20BalanceOf(tokenOut, address(this));
            if (outAfter < outBefore) revert InvariantViolation();
            amountOut = _settleTokenOut(tokenOut, outAfter - outBefore, minAmountOut, recipient, "V3_TOK_OUT");
        } else {
            amountOut = ISwapRouter02(router).exactInput(
                ISwapRouter02.ExactInputParams({
                    path: path,
                    recipient: recipient,
                    amountIn: swapIn,
                    amountOutMinimum: minAmountOut
                })
            );
            _safeApprove(tokenIn, router, 0);
            if (_erc20BalanceOf(tokenIn, address(this)) < accruedTokenFees[tokenIn]) revert InvariantViolation();
            emit SnipeSwapExecuted("V3_TOK_IN", msg.sender, tokenIn, recipient, grossIn, feeIn, swapIn);
        }
    }

    /**
     * @notice Universal passthrough for ANY ERC20-to-ERC20 swap via Kyber MetaRouter, Uniswap V4
     *         UniversalRouter, Pons Router, etc. (e.g. USDG -> OFFROUTER or OFFROUTER -> USDG).
     *         Set feeOnOutput=false when swapCalldata is quoted on netAmountIn and sends directly to user.
     *         Set feeOnOutput=true when swapCalldata delivers tokenOut to address(this) for output fee split.
     */
    function executeApprovedTokenSwap(
        address router,
        address tokenIn,
        address tokenOut,
        uint256 tokenAmountIn,
        bytes calldata swapCalldata,
        uint256 minAmountOut,
        address recipient,
        bool feeOnOutput,
        uint256 deadline
    ) external nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenAmountIn == 0) revert ZeroAmount();
        if (!approvedRouters[router]) revert RouterNotApproved();
        if (router.code.length == 0) revert NotAContract();
        if (recipient == address(0)) revert InvalidAddress();
        _validateTokenPair(tokenIn, tokenOut);

        (uint256 grossIn, uint256 feeIn, uint256 swapIn) =
            _prepareTokenInForSwap(tokenIn, router, tokenAmountIn, feeOnOutput);

        uint256 outBefore = feeOnOutput ? _erc20BalanceOf(tokenOut, address(this)) : 0;
        (bool ok, ) = router.call(swapCalldata);
        if (!ok) revert ExternalSwapFailed();
        _safeApprove(tokenIn, router, 0);

        if (feeOnOutput) {
            uint256 outAfter = _erc20BalanceOf(tokenOut, address(this));
            if (outAfter < outBefore) revert InvariantViolation();
            _settleTokenOut(tokenOut, outAfter - outBefore, minAmountOut, recipient, "APPROVED_TOK_OUT");
        } else {
            if (_erc20BalanceOf(tokenIn, address(this)) < accruedTokenFees[tokenIn]) revert InvariantViolation();
            emit SnipeSwapExecuted("APPROVED_TOK_IN", msg.sender, tokenIn, recipient, grossIn, feeIn, swapIn);
        }
    }

    // -------------------------------------------------------------------------
    // TREASURY VAULT WITHDRAWALS & ADMIN GOVERNANCE
    // -------------------------------------------------------------------------

    function getFeeTokens() external view returns (address[] memory) {
        return _feeTokens;
    }

    function withdrawFees(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert InvalidAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount > accruedFees) revert InsufficientAccruedFees();

        accruedFees -= amount;
        _safeTransferEth(to, amount);

        emit FeesWithdrawn(to, amount, accruedFees);
    }

    function withdrawAllFees() external onlyOwner nonReentrant {
        uint256 amount = accruedFees;
        if (amount == 0) revert ZeroAmount();
        address dest = treasury;
        if (dest == address(0)) revert InvalidAddress();

        accruedFees = 0;
        _safeTransferEth(dest, amount);

        emit FeesWithdrawn(dest, amount, 0);
    }

    function withdrawTokenFees(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0) || to == address(0)) revert InvalidAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 accrued = accruedTokenFees[token];
        if (amount > accrued) revert InsufficientAccruedTokenFees();

        accruedTokenFees[token] = accrued - amount;
        _safeTransferToken(token, to, amount);

        emit TokenFeesWithdrawn(token, to, amount, accruedTokenFees[token]);
    }

    function withdrawAllTokenFees(address token) external onlyOwner nonReentrant {
        if (token == address(0)) revert InvalidAddress();
        address dest = treasury;
        if (dest == address(0)) revert InvalidAddress();
        uint256 amount = accruedTokenFees[token];
        if (amount == 0) revert ZeroAmount();

        accruedTokenFees[token] = 0;
        _safeTransferToken(token, dest, amount);

        emit TokenFeesWithdrawn(token, dest, amount, 0);
    }

    function withdrawAllTokenFeesBatch(address[] calldata tokens) external onlyOwner nonReentrant {
        address dest = treasury;
        if (dest == address(0)) revert InvalidAddress();
        for (uint256 i = 0; i < tokens.length; i++) {
            address token = tokens[i];
            if (token == address(0)) revert InvalidAddress();
            uint256 amount = accruedTokenFees[token];
            if (amount > 0) {
                accruedTokenFees[token] = 0;
                _safeTransferToken(token, dest, amount);
                emit TokenFeesWithdrawn(token, dest, amount, 0);
            }
        }
    }

    function rescueERC20(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0) || to == address(0)) revert InvalidAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 bal = _erc20BalanceOf(token, address(this));
        uint256 reserved = accruedTokenFees[token];
        if (bal <= reserved || amount > bal - reserved) revert InsufficientExcessTokens();
        _safeTransferToken(token, to, amount);
        emit TokenRescued(token, to, amount);
    }

    function setFeeBps(uint16 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        uint16 old = feeBps;
        feeBps = newFeeBps;
        emit FeeUpdated(old, newFeeBps);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert InvalidAddress();
        address old = treasury;
        treasury = newTreasury;
        emit TreasuryUpdated(old, newTreasury);
    }

    function setPaused(bool nextPaused) external onlyOwner {
        paused = nextPaused;
        emit PausedStateChanged(nextPaused);
    }

    function setStrictCurveAllowlist(bool strict) external onlyOwner {
        strictCurveAllowlist = strict;
        emit CurveAllowlistToggled(strict);
    }

    function setApprovedCurve(address curve, bool approved) external onlyOwner {
        if (curve == address(0)) revert InvalidAddress();
        approvedCurves[curve] = approved;
        emit CurveApprovalUpdated(curve, approved);
    }

    function setApprovedRouter(address router, bool approved) external onlyOwner {
        if (router == address(0) || router == weth || router == address(this)) revert InvalidAddress();
        approvedRouters[router] = approved;
        emit RouterApprovalUpdated(router, approved);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert OnlyPendingOwner();
        address old = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(old, msg.sender);
    }

    // -------------------------------------------------------------------------
    // INTERNAL HELPERS
    // -------------------------------------------------------------------------

    function _pullTokens(address token, address from, uint256 amountIn) private returns (uint256 actual) {
        uint256 balBefore = _erc20BalanceOf(token, address(this));
        _safeTransferFrom(token, from, address(this), amountIn);
        actual = _erc20BalanceOf(token, address(this)) - balBefore;
        if (actual == 0) revert ZeroAmount();
    }

    function _settleEthOut(
        uint256 ethReceived,
        uint256 minEthOut,
        address recipient,
        bytes32 venue,
        address tokenOrTarget
    ) private returns (uint256 netEth) {
        uint256 fee = (ethReceived * feeBps) / BPS_DENOMINATOR;
        netEth = ethReceived - fee;
        if (netEth < minEthOut) revert InsufficientEthOutput();

        if (fee > 0) accruedFees += fee;
        if (netEth > 0) _safeTransferEth(recipient, netEth);

        if (address(this).balance < accruedFees) revert InvariantViolation();

        emit SnipeSwapExecuted(venue, msg.sender, tokenOrTarget, recipient, ethReceived, fee, netEth);
    }

    function _validateTokenPair(address tokenIn, address tokenOut) private view {
        if (tokenIn == address(0) || tokenOut == address(0)) revert InvalidAddress();
        if (tokenIn == tokenOut || tokenIn == address(this) || tokenOut == address(this)) revert InvalidToken();
        if (tokenIn.code.length == 0 || tokenOut.code.length == 0) revert NotAContract();
    }

    function _prepareTokenInForSwap(
        address tokenIn,
        address router,
        uint256 tokenAmountIn,
        bool feeOnOutput
    ) private returns (uint256 grossIn, uint256 feeIn, uint256 swapIn) {
        grossIn = _pullTokens(tokenIn, msg.sender, tokenAmountIn);
        if (feeOnOutput) {
            feeIn = 0;
            swapIn = grossIn;
        } else {
            feeIn = (grossIn * feeBps) / BPS_DENOMINATOR;
            swapIn = grossIn - feeIn;
            _recordTokenFee(tokenIn, feeIn);
        }
        _safeApprove(tokenIn, router, swapIn);
    }

    function _settleTokenOut(
        address tokenOut,
        uint256 amountReceived,
        uint256 minAmountOut,
        address recipient,
        bytes32 venue
    ) private returns (uint256 netOut) {
        uint256 fee = (amountReceived * feeBps) / BPS_DENOMINATOR;
        netOut = amountReceived - fee;
        if (netOut < minAmountOut) revert InsufficientOutputAmount();

        _recordTokenFee(tokenOut, fee);
        if (netOut > 0) _safeTransferToken(tokenOut, recipient, netOut);

        if (_erc20BalanceOf(tokenOut, address(this)) < accruedTokenFees[tokenOut]) revert InvariantViolation();

        emit SnipeSwapExecuted(venue, msg.sender, tokenOut, recipient, amountReceived, fee, netOut);
    }

    function _recordTokenFee(address token, uint256 fee) private {
        if (fee > 0) {
            accruedTokenFees[token] += fee;
            if (!_isTrackedFeeToken[token]) {
                _isTrackedFeeToken[token] = true;
                _feeTokens.push(token);
            }
        }
    }

    function _safeTransferToken(address token, address to, uint256 value) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, value));
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _ensureWethAllowance(address router, uint256 needed) private {
        if (_erc20Allowance(weth, address(this), router) < needed) {
            _safeApprove(weth, router, type(uint256).max);
        }
    }

    function _safeTransferEth(address to, uint256 value) private {
        (bool ok, ) = to.call{value: value}("");
        if (!ok) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, value));
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 value) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, value));
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) {
            (bool ok0, bytes memory ret0) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, 0));
            if (!ok0 || (ret0.length > 0 && !abi.decode(ret0, (bool)))) revert TransferFailed();
            if (value > 0) {
                (bool ok2, bytes memory ret2) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, value));
                if (!ok2 || (ret2.length > 0 && !abi.decode(ret2, (bool)))) revert TransferFailed();
            }
        }
    }

    function _erc20BalanceOf(address token, address account) private view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        if (!ok || ret.length < 32) return 0;
        return abi.decode(ret, (uint256));
    }

    function _erc20Allowance(address token, address ownerAddr, address spender) private view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0xdd62ed3e, ownerAddr, spender));
        if (!ok || ret.length < 32) return 0;
        return abi.decode(ret, (uint256));
    }
}
