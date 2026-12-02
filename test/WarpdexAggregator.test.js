const { expect } = require("chai");
const { ethers } = require("hardhat");

describe("WarpdexAggregator (#4663 Multi-DEX V2/V3/V4/Pons Atomic Aggregator)", function () {
  const INITIAL_FEE_BPS = 20n; // 0.20%
  const MOCK_PONS_FACTORY = "0x7ed598bcef8bd9edd8c97a195c6d13f40801ec7e";

  async function futureDeadline(offsetSec = 300) {
    const block = await ethers.provider.getBlock("latest");
    return BigInt(block.timestamp + offsetSec);
  }

  function encodeV3Path(tokens, fees) {
    let encoded = tokens[0].toLowerCase();
    for (let i = 0; i < fees.length; i++) {
      const feeHex = fees[i].toString(16).padStart(6, "0");
      encoded += feeHex + tokens[i + 1].toLowerCase().slice(2);
    }
    return encoded;
  }

  async function deployFixture() {
    const [owner, treasury, trader, recipient, other] = await ethers.getSigners();

    const ERC20 = await ethers.getContractFactory("MockERC20");
    const ponsToken = await ERC20.deploy();
    const v3Token = await ERC20.deploy();
    const usdgToken = await ERC20.deploy();
    const nvdaToken = await ERC20.deploy();

    const WETH9 = await ethers.getContractFactory("MockWETH9");
    const weth = await WETH9.deploy();

    const PonsCurve = await ethers.getContractFactory("MockPonsCurve");
    const ponsCurve = await PonsCurve.deploy(await ponsToken.getAddress());

    const V3Router = await ethers.getContractFactory("MockV3Router02");
    const v3Router = await V3Router.deploy(await weth.getAddress(), await v3Token.getAddress());

    const V2Router = await ethers.getContractFactory("MockV2Router02");
    const v2Router = await V2Router.deploy(await weth.getAddress());

    const UniversalV4 = await ethers.getContractFactory("MockUniversalV4Router");
    const v4Router = await UniversalV4.deploy(await weth.getAddress());

    // Seed liquidity into mock venues
    await weth.deposit({ value: ethers.parseEther("25") });
    await weth.transfer(await v3Router.getAddress(), ethers.parseEther("10"));
    await weth.transfer(await v4Router.getAddress(), ethers.parseEther("10"));
    await owner.sendTransaction({ to: await ponsCurve.getAddress(), value: ethers.parseEther("10") });
    await owner.sendTransaction({ to: await v2Router.getAddress(), value: ethers.parseEther("10") });
    await owner.sendTransaction({ to: await v4Router.getAddress(), value: ethers.parseEther("10") });

    const Router = await ethers.getContractFactory("WarpdexAggregator");
    const router = await Router.deploy(
      await weth.getAddress(),
      await v3Router.getAddress(),
      MOCK_PONS_FACTORY,
      treasury.address,
      INITIAL_FEE_BPS,
      [await v2Router.getAddress()] // pre-approve V2 at deploy; leave v4Router unapproved to test dynamic add
    );

    return {
      owner,
      treasury,
      trader,
      recipient,
      other,
      router,
      weth,
      ponsToken,
      ponsCurve,
      v3Token,
      v3Router,
      v2Router,
      v4Router,
      usdgToken,
      nvdaToken,
    };
  }

  it("initializes approvedRouters and supports adding future routers dynamically without redeploy", async function () {
    const { router, owner, treasury, v3Router, v2Router, v4Router, v3Token } = await deployFixture();
    const v3Addr = await v3Router.getAddress();
    const v2Addr = await v2Router.getAddress();
    const v4Addr = await v4Router.getAddress();

    expect(await router.feeBps()).to.equal(20n);
    expect(await router.MAX_FEE_BPS()).to.equal(100n);
    expect(await router.approvedRouters(v3Addr)).to.equal(true);
    expect(await router.approvedRouters(v2Addr)).to.equal(true);
    expect(await router.approvedRouters(v4Addr)).to.equal(false);

    // Unapproved future router must revert
    const deadline = await futureDeadline();
    const swapData = v4Router.interface.encodeFunctionData("swapV4Buy", [await v3Token.getAddress(), owner.address]);
    await expect(
      router.executeApprovedEthSwap(v4Addr, await v3Token.getAddress(), swapData, deadline, {
        value: ethers.parseEther("0.1"),
      })
    ).to.be.revertedWithCustomError(router, "RouterNotApproved");

    // Owner adds v4Router / any future router in 1 transaction without redeploying WarpdexAggregator
    await expect(router.connect(owner).setApprovedRouter(v4Addr, true))
      .to.emit(router, "RouterApprovalUpdated")
      .withArgs(v4Addr, true);
    expect(await router.approvedRouters(v4Addr)).to.equal(true);

    expect(await router.treasury()).to.equal(treasury.address);
  });

  it("supports Uniswap V2 multi-hop (ETH -> USDG -> NVDA) buy and sell with 0.20% accrued fee", async function () {
    const { router, trader, recipient, v2Router, weth, usdgToken, nvdaToken } = await deployFixture();
    const v2Addr = await v2Router.getAddress();
    const wethAddr = await weth.getAddress();
    const usdgAddr = await usdgToken.getAddress();
    const nvdaAddr = await nvdaToken.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline();

    const buyPath = [wethAddr, usdgAddr, nvdaAddr];
    await router.connect(trader).buyV2WithFee(v2Addr, buyPath, 1n, recipient.address, deadline, {
      value: ethers.parseEther("1.0"),
    });

    // 0.002 ETH accrued fee, 0.998 ETH swapped at 400 rate -> 399.2 NVDA tokens
    expect(await router.accruedFees()).to.equal(ethers.parseEther("0.002"));
    expect(await nvdaToken.balanceOf(recipient.address)).to.equal(ethers.parseEther("399.2"));

    // Sell 400 NVDA back via [NVDA, USDG, WETH] -> 1.0 ETH gross -> 0.002 fee + 0.998 net ETH
    await nvdaToken.mint(trader.address, ethers.parseEther("400"));
    await nvdaToken.connect(trader).approve(routerAddr, ethers.parseEther("400"));
    const recBefore = await ethers.provider.getBalance(recipient.address);

    await router
      .connect(trader)
      .sellV2WithFee(
        v2Addr,
        [nvdaAddr, usdgAddr, wethAddr],
        ethers.parseEther("400"),
        ethers.parseEther("0.99"),
        recipient.address,
        deadline
      );

    expect((await ethers.provider.getBalance(recipient.address)) - recBefore).to.equal(ethers.parseEther("0.998"));
    expect(await router.accruedFees()).to.equal(ethers.parseEther("0.004"));
    expect(await nvdaToken.allowance(routerAddr, v2Addr)).to.equal(0n);
  });

  it("supports Uniswap V3 single-hop and multi-hop (WETH -> USDG -> Stock/Token) with path safety checks", async function () {
    const { router, trader, recipient, v3Router, v3Token, weth, usdgToken, nvdaToken } = await deployFixture();
    const v3Addr = await v3Router.getAddress();
    const wethAddr = await weth.getAddress();
    const usdgAddr = await usdgToken.getAddress();
    const nvdaAddr = await nvdaToken.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline();

    // Single-hop V3 buy & sell
    await router.connect(trader).buyV3WithFee(v3Addr, await v3Token.getAddress(), 3000, 1n, recipient.address, deadline, {
      value: ethers.parseEther("1.0"),
    });
    expect(await v3Token.balanceOf(recipient.address)).to.equal(ethers.parseEther("499")); // 0.998 * 500

    // Multi-hop V3 buy through USDG -> NVDA
    const buyMultiPath = encodeV3Path([wethAddr, usdgAddr, nvdaAddr], [3000, 3000]);
    await router
      .connect(trader)
      .buyV3MultiHopWithFee(v3Addr, buyMultiPath, nvdaAddr, 1n, recipient.address, deadline, {
        value: ethers.parseEther("2.0"),
      });
    expect(await nvdaToken.balanceOf(recipient.address)).to.equal(ethers.parseEther("998")); // 1.996 * 500

    // Reject spoofed path not starting with WETH
    const badPath = encodeV3Path([usdgAddr, nvdaAddr], [3000]);
    await expect(
      router.connect(trader).buyV3MultiHopWithFee(v3Addr, badPath, nvdaAddr, 1n, recipient.address, deadline, {
        value: ethers.parseEther("0.1"),
      })
    ).to.be.revertedWithCustomError(router, "InvalidPath");

    // Multi-hop V3 sell: 500 NVDA -> USDG -> WETH -> unwrap ETH -> 0.20% fee
    await nvdaToken.mint(trader.address, ethers.parseEther("500"));
    await nvdaToken.connect(trader).approve(routerAddr, ethers.parseEther("500"));
    const recBefore = await ethers.provider.getBalance(recipient.address);
    const sellMultiPath = encodeV3Path([nvdaAddr, usdgAddr, wethAddr], [3000, 3000]);

    await router
      .connect(trader)
      .sellV3MultiHopWithFee(
        v3Addr,
        nvdaAddr,
        sellMultiPath,
        ethers.parseEther("500"),
        ethers.parseEther("0.99"),
        recipient.address,
        deadline
      );

    expect((await ethers.provider.getBalance(recipient.address)) - recBefore).to.equal(ethers.parseEther("0.998"));
    expect(await nvdaToken.allowance(routerAddr, v3Addr)).to.equal(0n);
    expect(await weth.balanceOf(routerAddr)).to.equal(0n);
  });

  it("supports Uniswap V4 / Universal / Meta Aggregator routers added dynamically with ETH & WETH settlement", async function () {
    const { router, owner, trader, treasury, recipient, v4Router, nvdaToken, weth } = await deployFixture();
    const v4Addr = await v4Router.getAddress();
    const nvdaAddr = await nvdaToken.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline();

    // Add V4 / Universal router cleanly post-deployment
    await router.connect(owner).setApprovedRouter(v4Addr, true);

    // 1. ETH Swap passthrough (e.g. Uniswap V4 Pons graduated pool)
    const buyCall = v4Router.interface.encodeFunctionData("swapV4Buy", [nvdaAddr, recipient.address]);
    await router.connect(trader).executeApprovedEthSwap(v4Addr, nvdaAddr, buyCall, deadline, {
      value: ethers.parseEther("1.0"),
    });
    expect(await nvdaToken.balanceOf(recipient.address)).to.equal(ethers.parseEther("798.4")); // 0.998 * 800
    expect(await router.accruedFees()).to.equal(ethers.parseEther("0.002"));

    // 2. Token sell passthrough returning Native ETH directly
    await nvdaToken.mint(trader.address, ethers.parseEther("800"));
    await nvdaToken.connect(trader).approve(routerAddr, ethers.parseEther("800"));
    const sellEthCall = v4Router.interface.encodeFunctionData("swapV4SellToEth", [
      nvdaAddr,
      ethers.parseEther("800"),
    ]);
    const recBefore1 = await ethers.provider.getBalance(recipient.address);
    await router
      .connect(trader)
      .executeApprovedTokenSell(
        v4Addr,
        nvdaAddr,
        ethers.parseEther("800"),
        sellEthCall,
        ethers.parseEther("0.99"),
        recipient.address,
        deadline
      );
    expect((await ethers.provider.getBalance(recipient.address)) - recBefore1).to.equal(ethers.parseEther("0.998"));

    // 3. Token sell passthrough returning WETH (auto-unwrapped cleanly)
    await nvdaToken.mint(trader.address, ethers.parseEther("800"));
    await nvdaToken.connect(trader).approve(routerAddr, ethers.parseEther("800"));
    const sellWethCall = v4Router.interface.encodeFunctionData("swapV4SellToWeth", [
      nvdaAddr,
      ethers.parseEther("800"),
    ]);
    const recBefore2 = await ethers.provider.getBalance(recipient.address);
    await router
      .connect(trader)
      .executeApprovedTokenSell(
        v4Addr,
        nvdaAddr,
        ethers.parseEther("800"),
        sellWethCall,
        ethers.parseEther("0.99"),
        recipient.address,
        deadline
      );
    expect((await ethers.provider.getBalance(recipient.address)) - recBefore2).to.equal(ethers.parseEther("0.998"));
    expect(await weth.balanceOf(routerAddr)).to.equal(0n);

    // Withdraw accumulated 0.006 ETH to treasury
    const treasuryBefore = await ethers.provider.getBalance(treasury.address);
    await router.connect(owner).withdrawAllFees();
    expect((await ethers.provider.getBalance(treasury.address)) - treasuryBefore).to.equal(ethers.parseEther("0.006"));
  });

  it("handles Pons pre-migration, fee-on-transfer taxed tokens, pause, deadline, reentrancy, and ownership controls", async function () {
    const { router, owner, treasury, trader, other, ponsCurve, ponsToken, v3Router, v3Token, weth } =
      await deployFixture();
    const routerAddr = await router.getAddress();
    const validDeadline = await futureDeadline(300);

    // Pons buy + sell
    await router.connect(trader).buyPonsWithFee(await ponsCurve.getAddress(), 1n, trader.address, validDeadline, {
      value: ethers.parseEther("1.0"),
    });
    expect(await ponsToken.balanceOf(trader.address)).to.equal(ethers.parseEther("998"));
    expect(await router.accruedFees()).to.equal(ethers.parseEther("0.002"));

    // Taxed 5% ERC20 sell through V3
    const Taxed = await ethers.getContractFactory("MockTaxedERC20");
    const taxed = await Taxed.deploy();
    await taxed.mint(trader.address, ethers.parseEther("500"));
    await taxed.connect(trader).approve(routerAddr, ethers.parseEther("500"));
    await router
      .connect(trader)
      .sellV3WithFee(
        await v3Router.getAddress(),
        await taxed.getAddress(),
        3000,
        ethers.parseEther("500"),
        ethers.parseEther("0.94"),
        other.address,
        validDeadline
      );
    expect(await taxed.allowance(routerAddr, await v3Router.getAddress())).to.equal(0n);

    // Anti-exploit checks
    const latest = await ethers.provider.getBlock("latest");
    await expect(
      router.connect(trader).buyPonsWithFee(await ponsCurve.getAddress(), 1n, trader.address, BigInt(latest.timestamp - 1), {
        value: ethers.parseEther("0.1"),
      })
    ).to.be.revertedWithCustomError(router, "DeadlineExpired");

    await expect(trader.sendTransaction({ to: routerAddr, value: ethers.parseEther("0.1") })).to.be.revertedWithCustomError(
      router,
      "UnexpectedEth"
    );

    const Attacker = await ethers.getContractFactory("ReentrantAttacker");
    const attacker = await Attacker.deploy(routerAddr);
    await expect(
      router.connect(trader).buyPonsWithFee(await attacker.getAddress(), 0, trader.address, validDeadline, {
        value: ethers.parseEther("0.5"),
      })
    ).to.be.revertedWithCustomError(router, "ExternalSwapFailed");

    // Pause blocks swaps while withdrawAllFees stays active
    await router.connect(owner).setPaused(true);
    await expect(
      router.connect(trader).buyV3WithFee(await v3Router.getAddress(), await v3Token.getAddress(), 3000, 0, trader.address, validDeadline, {
        value: ethers.parseEther("0.1"),
      })
    ).to.be.revertedWithCustomError(router, "ContractPaused");
    const treasuryBefore = await ethers.provider.getBalance(treasury.address);
    await router.connect(owner).withdrawAllFees();
    expect((await ethers.provider.getBalance(treasury.address)) - treasuryBefore).to.be.greaterThan(0n);
    await router.connect(owner).setPaused(false);

    // Adjustable fee + rescue + 2-step ownership
    await expect(router.connect(owner).setFeeBps(101n)).to.be.revertedWithCustomError(router, "FeeTooHigh");
    await router.connect(owner).setFeeBps(25n);
    expect(await router.feeBps()).to.equal(25n);

    await v3Token.mint(routerAddr, ethers.parseEther("5"));
    await router.connect(owner).rescueERC20(await v3Token.getAddress(), treasury.address, ethers.parseEther("5"));
    expect(await v3Token.balanceOf(treasury.address)).to.equal(ethers.parseEther("5"));
    expect(await weth.balanceOf(routerAddr)).to.equal(0n);

    await router.connect(owner).transferOwnership(other.address);
    await router.connect(other).acceptOwnership();
    expect(await router.owner()).to.equal(other.address);
  });

  it("supports Universal ERC20-to-ERC20 swaps (USDG <-> OFFROUTER / NVDA) across V2, V3, and MetaRouter/V4", async function () {
    const { router, owner, trader, treasury, recipient, v2Router, v3Router, v4Router, usdgToken, nvdaToken, ponsToken } =
      await deployFixture();
    const routerAddr = await router.getAddress();
    const v2Addr = await v2Router.getAddress();
    const v3Addr = await v3Router.getAddress();
    const v4Addr = await v4Router.getAddress();
    const usdgAddr = await usdgToken.getAddress();
    const nvdaAddr = await nvdaToken.getAddress();
    const offrouterAddr = await ponsToken.getAddress();
    const deadline = await futureDeadline();

    await router.connect(owner).setApprovedRouter(v4Addr, true);

    // 1. USDG -> OFFROUTER via MetaRouter/V4 (feeOnOutput=false => collects USDG stablecoin fee!)
    await usdgToken.mint(trader.address, ethers.parseEther("1000"));
    await usdgToken.connect(trader).approve(routerAddr, ethers.parseEther("1000"));
    const netUsdg = ethers.parseEther("998"); // 1000 - 0.20% = 998 USDG
    const metaBuyCall = v4Router.interface.encodeFunctionData("swapV4TokenToToken", [
      usdgAddr,
      offrouterAddr,
      netUsdg,
      recipient.address,
    ]);
    await router
      .connect(trader)
      .executeApprovedTokenSwap(
        v4Addr,
        usdgAddr,
        offrouterAddr,
        ethers.parseEther("1000"),
        metaBuyCall,
        ethers.parseEther("4900"),
        recipient.address,
        false,
        deadline
      );
    expect(await usdgToken.balanceOf(routerAddr)).to.equal(ethers.parseEther("2"));
    expect(await router.accruedTokenFees(usdgAddr)).to.equal(ethers.parseEther("2"));
    expect(await ponsToken.balanceOf(recipient.address)).to.equal(ethers.parseEther("4990")); // 998 * 5
    expect(await usdgToken.allowance(routerAddr, v4Addr)).to.equal(0n);

    // 2. OFFROUTER -> USDG via MetaRouter/V4 (feeOnOutput=true => collects USDG fee on output!)
    await ponsToken.mint(trader.address, ethers.parseEther("100"));
    await ponsToken.connect(trader).approve(routerAddr, ethers.parseEther("100"));
    const metaSellCall = v4Router.interface.encodeFunctionData("swapV4TokenToToken", [
      offrouterAddr,
      usdgAddr,
      ethers.parseEther("100"),
      routerAddr,
    ]);
    const recUsdgBefore = await usdgToken.balanceOf(recipient.address);
    await router
      .connect(trader)
      .executeApprovedTokenSwap(
        v4Addr,
        offrouterAddr,
        usdgAddr,
        ethers.parseEther("100"),
        metaSellCall,
        ethers.parseEther("495"),
        recipient.address,
        true,
        deadline
      );
    // 100 OFFROUTER * 5 = 500 USDG gross -> 1 USDG fee, 499 USDG to recipient
    expect((await usdgToken.balanceOf(recipient.address)) - recUsdgBefore).to.equal(ethers.parseEther("499"));
    expect(await router.accruedTokenFees(usdgAddr)).to.equal(ethers.parseEther("3"));

    // 3. USDG -> NVDA via V2 & V3 Token-to-Token
    await usdgToken.mint(trader.address, ethers.parseEther("2000"));
    await usdgToken.connect(trader).approve(routerAddr, ethers.parseEther("2000"));
    await router
      .connect(trader)
      .swapV2TokenToTokenWithFee(
        v2Addr,
        [usdgAddr, nvdaAddr],
        ethers.parseEther("1000"),
        ethers.parseEther("2900"),
        recipient.address,
        false,
        deadline
      );
    expect(await router.accruedTokenFees(usdgAddr)).to.equal(ethers.parseEther("5")); // +2 USDG

    const v3TokPath = encodeV3Path([usdgAddr, nvdaAddr], [3000]);
    await router
      .connect(trader)
      .swapV3TokenToTokenWithFee(
        v3Addr,
        v3TokPath,
        ethers.parseEther("1000"),
        ethers.parseEther("1900"),
        recipient.address,
        false,
        deadline
      );
    expect(await router.accruedTokenFees(usdgAddr)).to.equal(ethers.parseEther("7")); // +2 USDG

    // Anti-exploit: rescueERC20 MUST NOT touch accounted accruedTokenFees
    await expect(
      router.connect(owner).rescueERC20(usdgAddr, treasury.address, ethers.parseEther("1"))
    ).to.be.revertedWithCustomError(router, "InsufficientExcessTokens");

    // Track fee tokens & batch withdraw to treasury
    expect(await router.getFeeTokens()).to.deep.equal([usdgAddr]);
    await router.connect(owner).withdrawTokenFees(usdgAddr, treasury.address, ethers.parseEther("2"));
    expect(await usdgToken.balanceOf(treasury.address)).to.equal(ethers.parseEther("2"));
    await router.connect(owner).withdrawAllTokenFeesBatch([usdgAddr]);
    expect(await usdgToken.balanceOf(treasury.address)).to.equal(ethers.parseEther("7"));
    expect(await router.accruedTokenFees(usdgAddr)).to.equal(0n);
  });
});
