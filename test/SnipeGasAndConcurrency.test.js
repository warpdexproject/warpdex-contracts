const { expect } = require("chai");
const { ethers, network } = require("hardhat");

describe("WarpdexAggregator - Precision Gas Benchmark & 5-Wallet Concurrent Same-Block Stress Test", function () {
  afterEach(async function () {
    await network.provider.send("evm_setAutomine", [true]);
  });
  const MOCK_PONS_FACTORY = "0x7ed598bcef8bd9edd8c97a195c6d13f40801ec7e";
  const ETH_USD_REF = 1687; // Live Robinhood ref price for readability
  const ROBINHOOD_L2_GWEI = 0.02;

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

  function formatGasStats(gasUsed) {
    const ethCost = (Number(gasUsed) * ROBINHOOD_L2_GWEI) / 1e9;
    const usdCost = ethCost * ETH_USD_REF;
    return `${gasUsed.toString()} gas (~${ethCost.toFixed(9)} ETH / ~$${usdCost.toFixed(6)} @ ${ROBINHOOD_L2_GWEI} Gwei)`;
  }

  async function deployBenchFixture() {
    const signers = await ethers.getSigners();
    const [owner, treasury, w1, w2, w3, w4, w5] = signers;

    const ERC20 = await ethers.getContractFactory("MockERC20");
    const ponsToken = await ERC20.deploy();
    const v3Token = await ERC20.deploy();
    const usdgToken = await ERC20.deploy();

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

    const Router = await ethers.getContractFactory("WarpdexAggregator");
    const router = await Router.deploy(
      await weth.getAddress(),
      await v3Router.getAddress(),
      MOCK_PONS_FACTORY,
      treasury.address,
      20n, // 0.20%
      [await v2Router.getAddress(), await v4Router.getAddress()]
    );

    return {
      owner,
      treasury,
      fleet: [w1, w2, w3, w4, w5],
      router,
      weth,
      ponsCurve,
      ponsToken,
      v3Router,
      v3Token,
      v2Router,
      v4Router,
      usdgToken,
    };
  }

  it("benchmarks exact gas overhead: Direct call vs WarpdexAggregator (cold & warm)", async function () {
    const { fleet, router, weth, ponsCurve, v3Router, v3Token, v2Router, v4Router, usdgToken } =
      await deployBenchFixture();
    const [w1, w2] = fleet;
    const deadline = await futureDeadline(600);
    const amount = ethers.parseEther("0.01");

    // 1. Pons Curve Direct vs WarpdexAggregator (1st cold tx & 2nd warm tx)
    const directPonsTx = await ponsCurve.connect(w1).buy(amount, 1n, w1.address, { value: amount });
    const directPonsGas = (await directPonsTx.wait()).gasUsed;

    const viaRouterPonsColdTx = await router
      .connect(w1)
      .buyPonsWithFee(await ponsCurve.getAddress(), 1n, w1.address, deadline, { value: amount });
    const viaRouterPonsColdGas = (await viaRouterPonsColdTx.wait()).gasUsed;

    const viaRouterPonsWarmTx = await router
      .connect(w2)
      .buyPonsWithFee(await ponsCurve.getAddress(), 1n, w2.address, deadline, { value: amount });
    const viaRouterPonsWarmGas = (await viaRouterPonsWarmTx.wait()).gasUsed;

    // 2. V3 Single-Hop via WarpdexAggregator (1st tx caches max allowance vs 2nd warm tx)
    const viaRouterV3ColdTx = await router
      .connect(w1)
      .buyV3WithFee(await v3Router.getAddress(), await v3Token.getAddress(), 3000, 1n, w1.address, deadline, {
        value: amount,
      });
    const viaRouterV3ColdGas = (await viaRouterV3ColdTx.wait()).gasUsed;

    const viaRouterV3WarmTx = await router
      .connect(w2)
      .buyV3WithFee(await v3Router.getAddress(), await v3Token.getAddress(), 3000, 1n, w2.address, deadline, {
        value: amount,
      });
    const viaRouterV3WarmGas = (await viaRouterV3WarmTx.wait()).gasUsed;

    // 3. V3 Multi-Hop & V2 & V4 Passthrough
    const v3MultiTx = await router
      .connect(w1)
      .buyV3MultiHopWithFee(
        await v3Router.getAddress(),
        encodeV3Path([await weth.getAddress(), await usdgToken.getAddress(), await v3Token.getAddress()], [3000, 3000]),
        await v3Token.getAddress(),
        1n,
        w1.address,
        deadline,
        { value: amount }
      );
    const v3MultiGas = (await v3MultiTx.wait()).gasUsed;

    const v2Tx = await router
      .connect(w1)
      .buyV2WithFee(
        await v2Router.getAddress(),
        [await weth.getAddress(), await v3Token.getAddress()],
        1n,
        w1.address,
        deadline,
        { value: amount }
      );
    const v2Gas = (await v2Tx.wait()).gasUsed;

    const v4Tx = await router
      .connect(w1)
      .executeApprovedEthSwap(
        await v4Router.getAddress(),
        await v3Token.getAddress(),
        v4Router.interface.encodeFunctionData("swapV4Buy", [await v3Token.getAddress(), w1.address]),
        deadline,
        { value: amount }
      );
    const v4Gas = (await v4Tx.wait()).gasUsed;

    const ponsColdOverhead = viaRouterPonsColdGas - directPonsGas;
    const ponsWarmOverhead = viaRouterPonsWarmGas - directPonsGas;

    console.log("\n    --- PRECISION GAS BENCHMARK (Robinhood L2 @ 0.02 Gwei) ---");
    console.log("    Pons Direct Baseline   :", formatGasStats(directPonsGas));
    console.log("    Pons Router (1st cold) :", formatGasStats(viaRouterPonsColdGas), `| overhead +${ponsColdOverhead}`);
    console.log("    Pons Router (2nd+ warm):", formatGasStats(viaRouterPonsWarmGas), `| overhead +${ponsWarmOverhead}`);
    console.log("    V3 Router (1st approve):", formatGasStats(viaRouterV3ColdGas));
    console.log("    V3 Router (2nd+ warm)  :", formatGasStats(viaRouterV3WarmGas));
    console.log("    V3 Multi-Hop (USDG)    :", formatGasStats(v3MultiGas));
    console.log("    V2 Router              :", formatGasStats(v2Gas));
    console.log("    V4 / Universal Pass    :", formatGasStats(v4Gas));

    expect(viaRouterV3WarmGas).to.be.lessThan(viaRouterV3ColdGas);
    expect(ponsWarmOverhead).to.be.lessThan(30000n);
  });

  it("executes 5 wallets concurrently in the EXACT SAME BLOCK with 100% wei-accurate fee accrual", async function () {
    const { fleet, router, ponsCurve, ponsToken } = await deployBenchFixture();
    const curveAddr = await ponsCurve.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline(600);

    // 5 wallets use random staggered sizes just like WarpDEX Agent AI Randomizer
    const ethAmounts = [
      ethers.parseEther("0.015"),
      ethers.parseEther("0.008"),
      ethers.parseEther("0.022"),
      ethers.parseEther("0.005"),
      ethers.parseEther("0.010"),
    ];
    const totalGross = ethAmounts.reduce((a, b) => a + b, 0n);
    const expectedTotalFee = (totalGross * 20n) / 10000n;

    // Turn off automine to force ALL 5 transactions into a SINGLE block concurrently
    await network.provider.send("evm_setAutomine", [false]);
    try {
      const pendingTxs = [];
      for (let i = 0; i < fleet.length; i++) {
        const wallet = fleet[i];
        const tx = await router
          .connect(wallet)
          .buyPonsWithFee(curveAddr, 1n, wallet.address, deadline, {
            value: ethAmounts[i],
            gasLimit: 300000n,
          });
        pendingTxs.push(tx);
      }

      // Mine 1 block containing all 5 concurrent wallet snipes
      await network.provider.send("evm_mine");
      const receipts = await Promise.all(
        pendingTxs.map(t => ethers.provider.getTransactionReceipt(t.hash))
      );

      const uniqueBlocks = new Set(receipts.map(r => r.blockNumber));
      expect(uniqueBlocks.size).to.equal(1); // All 5 confirmed in the exact same block!

      for (let i = 0; i < fleet.length; i++) {
        expect(receipts[i].status).to.equal(1);
        const expectedNet = ethAmounts[i] - (ethAmounts[i] * 20n) / 10000n;
        expect(await ponsToken.balanceOf(fleet[i].address)).to.equal(expectedNet * 1000n);
      }

      expect(await router.accruedFees()).to.equal(expectedTotalFee);
      expect(await ethers.provider.getBalance(routerAddr)).to.equal(expectedTotalFee);
    } finally {
      await network.provider.send("evm_setAutomine", [true]);
    }
  });

  it("isolates failure cleanly when 1 of 5 same-block snipers reverts on slippage (others still succeed)", async function () {
    const { fleet, router, ponsCurve, ponsToken } = await deployBenchFixture();
    const curveAddr = await ponsCurve.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline(600);
    const amt = ethers.parseEther("0.01");

    await network.provider.send("evm_setAutomine", [false]);
    try {
      // Wallet 1..2 & 4..5 pass realistic minTokensOut; Wallet 3 passes impossible minTokensOut causing ONLY Wallet 3 to revert
      const tx1 = await router.connect(fleet[0]).buyPonsWithFee(curveAddr, 1n, fleet[0].address, deadline, { value: amt, gasLimit: 300000n });
      const tx2 = await router.connect(fleet[1]).buyPonsWithFee(curveAddr, 1n, fleet[1].address, deadline, { value: amt, gasLimit: 300000n });
      const tx3 = await router
        .connect(fleet[2])
        .buyPonsWithFee(curveAddr, ethers.parseEther("99999999"), fleet[2].address, deadline, {
          value: amt,
          gasLimit: 300000n,
        });
      const tx4 = await router.connect(fleet[3]).buyPonsWithFee(curveAddr, 1n, fleet[3].address, deadline, { value: amt, gasLimit: 300000n });
      const tx5 = await router.connect(fleet[4]).buyPonsWithFee(curveAddr, 1n, fleet[4].address, deadline, { value: amt, gasLimit: 300000n });

      await network.provider.send("evm_mine");

      const receipts = await Promise.all(
        [tx1, tx2, tx3, tx4, tx5].map(t => ethers.provider.getTransactionReceipt(t.hash))
      );
      expect(new Set(receipts.map(r => r.blockNumber)).size).to.equal(1);
      expect(receipts[0].status).to.equal(1);
      expect(receipts[1].status).to.equal(1);
      expect(receipts[2].status).to.equal(0); // Wallet 3 reverted cleanly on slippage
      expect(receipts[3].status).to.equal(1);
      expect(receipts[4].status).to.equal(1);

      // Only 4 wallets succeeded -> accruedFees = 4 * 0.00002 ETH = 0.00008 ETH (exact to the wei!)
      const feePerWallet = (amt * 20n) / 10000n;
      expect(await router.accruedFees()).to.equal(feePerWallet * 4n);
      expect(await ethers.provider.getBalance(routerAddr)).to.equal(feePerWallet * 4n);
      expect(await ponsToken.balanceOf(fleet[2].address)).to.equal(0n);
      expect(await ponsToken.balanceOf(fleet[0].address)).to.equal((amt - feePerWallet) * 1000n);
    } finally {
      await network.provider.send("evm_setAutomine", [true]);
    }
  });

  it("executes 5 wallets concurrently on V3 in the EXACT SAME BLOCK (allowance cached after 1st tx)", async function () {
    const { fleet, router, v3Router, v3Token } = await deployBenchFixture();
    const v3RouterAddr = await v3Router.getAddress();
    const v3TokenAddr = await v3Token.getAddress();
    const routerAddr = await router.getAddress();
    const deadline = await futureDeadline(600);
    const amt = ethers.parseEther("0.01");

    await network.provider.send("evm_setAutomine", [false]);
    try {
      const txs = [];
      for (let i = 0; i < fleet.length; i++) {
        const tx = await router
          .connect(fleet[i])
          .buyV3WithFee(v3RouterAddr, v3TokenAddr, 3000, 1n, fleet[i].address, deadline, {
            value: amt,
            gasLimit: 350000n,
          });
        txs.push(tx);
      }

      await network.provider.send("evm_mine");
      const receipts = await Promise.all(
        txs.map(t => ethers.provider.getTransactionReceipt(t.hash))
      );

      expect(new Set(receipts.map(r => r.blockNumber)).size).to.equal(1);
      receipts.forEach(r => expect(r.status).to.equal(1));

      // First tx in block pays cold WETH approve; wallets 2..5 share cached allowance at lower gas
      console.log(
        "    5-Wallet Same-Block V3 Gas:",
        receipts.map((r, idx) => `W${idx + 1}=${r.gasUsed.toString()}`).join(" | ")
      );
      expect(receipts[1].gasUsed).to.be.lessThan(receipts[0].gasUsed);
      expect(receipts[4].gasUsed).to.be.lessThan(receipts[0].gasUsed);

      const expectedFeePerWallet = (amt * 20n) / 10000n;
      expect(await router.accruedFees()).to.equal(expectedFeePerWallet * 5n);
      expect(await ethers.provider.getBalance(routerAddr)).to.equal(expectedFeePerWallet * 5n);
      for (const w of fleet) {
        expect(await v3Token.balanceOf(w.address)).to.equal((amt - expectedFeePerWallet) * 500n);
      }
    } finally {
      await network.provider.send("evm_setAutomine", [true]);
    }
  });
});
