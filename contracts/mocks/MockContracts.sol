// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../WarpdexAggregator.sol";

contract MockERC20 {
    string public name = "MockToken";
    string public symbol = "MOCK";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "BAL");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public virtual returns (bool) {
        require(balanceOf[from] >= amount, "BAL");
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "ALLOW");
            allowance[from][msg.sender] = allowed - amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockWETH9 is MockERC20 {
    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 wad) external {
        require(balanceOf[msg.sender] >= wad, "WETH_BAL");
        balanceOf[msg.sender] -= wad;
        (bool ok, ) = msg.sender.call{value: wad}("");
        require(ok, "WETH_SEND");
    }

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }
}

contract MockPonsCurve {
    MockERC20 public immutable token;
    uint256 public constant RATE = 1000; // 1 ETH = 1000 tokens
    uint256 public lastEthReceived;

    constructor(address _token) {
        token = MockERC20(_token);
    }

    receive() external payable {}

    // Selector: 0x59a87bc1 -> buy(uint256,uint256,address)
    function buy(uint256 ethAmountIn, uint256 minTokensOut, address recipient) external payable {
        require(msg.value == ethAmountIn && msg.value > 0, "ETH_MISMATCH");
        lastEthReceived = msg.value;
        uint256 out = msg.value * RATE;
        require(out >= minTokensOut, "SLIPPAGE");
        token.mint(recipient, out);
    }

    // Selector: 0xd04c6983 -> sell(uint256,uint256,address)
    function sell(uint256 tokensIn, uint256 minEthOut, address recipient) external {
        require(token.transferFrom(msg.sender, address(this), tokensIn), "PULL");
        uint256 ethOut = tokensIn / RATE;
        require(ethOut >= minEthOut, "SLIPPAGE");
        (bool ok, ) = recipient.call{value: ethOut}("");
        require(ok, "ETH_OUT");
    }
}

contract MockV3Router02 {
    MockWETH9 public immutable weth;
    MockERC20 public immutable token;
    uint256 public constant RATE = 500; // 1 WETH = 500 tokens
    uint256 public lastAmountIn;

    constructor(address payable _weth, address _token) {
        weth = MockWETH9(_weth);
        token = MockERC20(_token);
    }

    function exactInputSingle(ISwapRouter02.ExactInputSingleParams calldata params) external payable returns (uint256 amountOut) {
        lastAmountIn = params.amountIn;
        if (params.tokenIn == address(weth)) {
            require(weth.transferFrom(msg.sender, address(this), params.amountIn), "WETH_PULL");
            amountOut = params.amountIn * RATE;
            require(amountOut >= params.amountOutMinimum, "SLIPPAGE");
            token.mint(params.recipient, amountOut);
        } else {
            require(MockERC20(params.tokenIn).transferFrom(msg.sender, address(this), params.amountIn), "TOK_PULL");
            amountOut = params.amountIn / RATE;
            require(amountOut >= params.amountOutMinimum, "SLIPPAGE");
            require(weth.transfer(params.recipient, amountOut), "WETH_OUT");
        }
    }

    function exactInput(ISwapRouter02.ExactInputParams calldata params) external payable returns (uint256 amountOut) {
        lastAmountIn = params.amountIn;
        address tokenIn = address(bytes20(params.path[0:20]));
        address tokenOut = address(bytes20(params.path[params.path.length - 20:]));
        if (tokenIn == address(weth)) {
            require(weth.transferFrom(msg.sender, address(this), params.amountIn), "WETH_PULL");
            amountOut = params.amountIn * RATE;
            require(amountOut >= params.amountOutMinimum, "SLIPPAGE");
            MockERC20(tokenOut).mint(params.recipient, amountOut);
        } else {
            require(MockERC20(tokenIn).transferFrom(msg.sender, address(this), params.amountIn), "TOK_PULL");
            if (tokenOut == address(weth)) {
                amountOut = params.amountIn / RATE;
                require(amountOut >= params.amountOutMinimum, "SLIPPAGE");
                require(MockERC20(tokenOut).transfer(params.recipient, amountOut), "TOK_OUT");
            } else {
                amountOut = params.amountIn * 2;
                require(amountOut >= params.amountOutMinimum, "SLIPPAGE");
                MockERC20(tokenOut).mint(params.recipient, amountOut);
            }
        }
    }
}

contract MockV2Router02 {
    address public immutable WETH;
    uint256 public constant RATE = 400; // 1 ETH = 400 tokens

    constructor(address _weth) {
        WETH = _weth;
    }

    receive() external payable {}

    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable {
        require(block.timestamp <= deadline, "EXP");
        require(path.length >= 2 && path[0] == WETH && msg.value > 0, "PATH");
        uint256 out = msg.value * RATE;
        require(out >= amountOutMin, "SLIPPAGE");
        MockERC20(path[path.length - 1]).mint(to, out);
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, "EXP");
        require(path.length >= 2 && path[path.length - 1] == WETH && amountIn > 0, "PATH");
        require(MockERC20(path[0]).transferFrom(msg.sender, address(this), amountIn), "PULL");
        uint256 ethOut = amountIn / RATE;
        require(ethOut >= amountOutMin, "SLIPPAGE");
        (bool ok, ) = to.call{value: ethOut}("");
        require(ok, "ETH_OUT");
    }

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, "EXP");
        require(path.length >= 2 && amountIn > 0, "PATH");
        require(MockERC20(path[0]).transferFrom(msg.sender, address(this), amountIn), "PULL");
        uint256 out = amountIn * 3;
        require(out >= amountOutMin, "SLIPPAGE");
        MockERC20(path[path.length - 1]).mint(to, out);
    }
}

contract MockUniversalV4Router {
    MockWETH9 public immutable weth;
    uint256 public constant RATE = 800; // 1 ETH = 800 tokens (e.g. Uniswap V4 Pons graduated)

    constructor(address payable _weth) {
        weth = MockWETH9(_weth);
    }

    receive() external payable {}

    function swapV4Buy(address tokenOut, address recipient) external payable {
        require(msg.value > 0, "ZERO");
        MockERC20(tokenOut).mint(recipient, msg.value * RATE);
    }

    function swapV4SellToEth(address tokenIn, uint256 amountIn) external {
        require(MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn), "PULL");
        uint256 ethOut = amountIn / RATE;
        (bool ok, ) = msg.sender.call{value: ethOut}("");
        require(ok, "ETH_SEND");
    }

    function swapV4SellToWeth(address tokenIn, uint256 amountIn) external {
        require(MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn), "PULL");
        uint256 wethOut = amountIn / RATE;
        require(weth.transfer(msg.sender, wethOut), "WETH_SEND");
    }

    function swapV4TokenToToken(address tokenIn, address tokenOut, uint256 amountIn, address recipient) external {
        require(MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn), "PULL");
        MockERC20(tokenOut).mint(recipient, amountIn * 5);
    }
}

contract ReentrantAttacker {
    WarpdexAggregator public immutable router;
    bool public attempted;

    constructor(address payable _router) {
        router = WarpdexAggregator(_router);
    }

    // Pretends to be a curve whose buy() tries to re-enter buyPonsWithFee
    function buy(uint256, uint256, address recipient) external payable {
        if (!attempted) {
            attempted = true;
            router.buyPonsWithFee{value: msg.value}(address(this), 0, recipient, block.timestamp + 60);
        }
    }
}

contract MockTaxedERC20 is MockERC20 {
    uint256 public constant TAX_PCT = 5; // 5% transfer tax

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(balanceOf[from] >= amount, "BAL");
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "ALLOW");
            allowance[from][msg.sender] = allowed - amount;
        }
        uint256 tax = (amount * TAX_PCT) / 100;
        uint256 net = amount - tax;
        balanceOf[from] -= amount;
        balanceOf[to] += net;
        balanceOf[address(0xdead)] += tax;
        return true;
    }
}

contract MockPullsLessCurve {
    // Malicious mock curve that claims ETH but tries to siphon extra from router via sell() returning 0
    receive() external payable {}

    function sell(uint256, uint256, address) external {
        // intentionally sends 0 ETH back
    }
}
