const { ethers } = require("hardhat");

// Official verified Robinhood Mainnet (#4663) contracts & routers
const ROBINHOOD_CONTRACTS = {
  weth: "0x0bd7d308f8e1639fab988df18a8011f41eacad73",
  v3Router02: "0xcaf681a66d020601342297493863e78c959e5cb2",
  ponsFactory: "0x7ed598bcef8bd9edd8c97a195c6d13f40801ec7e",
  universalRouter: "0x8876789976decbfcbbbe364623c63652db8c0904",
  ponsRouter: "0xe33e9e479df8802cb0866d5d05258bec4cf62948",
  kyberMetaRouter1: "0x6131b5fae19ea4f9d964eac0408e4408b66337b5",
  kyberMetaRouter2: "0x6868d319c8c9a78f7d39dc3602c5c917315132d7",
};

async function main() {
  const treasury = (process.env.TREASURY_ADDRESS || "").trim();
  const initialFeeBps = Number(process.env.INITIAL_FEE_BPS || "20");

  if (!treasury || !ethers.isAddress(treasury) || treasury === ethers.ZeroAddress) {
    throw new Error("Set valid non-zero TREASURY_ADDRESS in contracts/.env before deploying.");
  }
  if (!Number.isInteger(initialFeeBps) || initialFeeBps < 0 || initialFeeBps > 100) {
    throw new Error("INITIAL_FEE_BPS must be an integer between 0 and 100 (0% - 1.00%).");
  }

  const net = await ethers.provider.getNetwork();
  if (net.chainId !== 4663n) {
    throw new Error(`Expected Robinhood Mainnet chainId 4663, connected to ${net.chainId}.`);
  }

  for (const [name, addr] of Object.entries(ROBINHOOD_CONTRACTS)) {
    const code = await ethers.provider.getCode(addr);
    if (!code || code === "0x") {
      throw new Error(`Required contract ${name} (${addr}) has no bytecode on chain #4663.`);
    }
  }

  const [deployer] = await ethers.getSigners();
  if (!deployer) {
    throw new Error("Missing DEPLOYER_PRIVATE_KEY in contracts/.env.");
  }
  const balance = await ethers.provider.getBalance(deployer.address);
  if (balance === 0n) {
    throw new Error(`Deployer ${deployer.address} has 0 ETH on Robinhood Mainnet.`);
  }

  const initialRouters = [
    ROBINHOOD_CONTRACTS.universalRouter,
    ROBINHOOD_CONTRACTS.ponsRouter,
    ROBINHOOD_CONTRACTS.kyberMetaRouter1,
    ROBINHOOD_CONTRACTS.kyberMetaRouter2,
  ];

  console.log("Deploying WarpdexAggregator to Robinhood Mainnet (#4663)");
  console.log("Deployer:", deployer.address, "| Balance:", ethers.formatEther(balance), "ETH");
  console.log("Treasury:", treasury, "| Initial Fee:", initialFeeBps, "bps");
  console.log("Initial approved routers:", [ROBINHOOD_CONTRACTS.v3Router02, ...initialRouters]);

  const Router = await ethers.getContractFactory("WarpdexAggregator");
  const deployTx = await Router.getDeployTransaction(
    ROBINHOOD_CONTRACTS.weth,
    ROBINHOOD_CONTRACTS.v3Router02,
    ROBINHOOD_CONTRACTS.ponsFactory,
    treasury,
    initialFeeBps,
    initialRouters
  );
  const estGas = await ethers.provider.estimateGas({ from: deployer.address, data: deployTx.data });
  console.log("Estimated deploy gas:", estGas.toString());

  const router = await Router.deploy(
    ROBINHOOD_CONTRACTS.weth,
    ROBINHOOD_CONTRACTS.v3Router02,
    ROBINHOOD_CONTRACTS.ponsFactory,
    treasury,
    initialFeeBps,
    initialRouters
  );
  await router.waitForDeployment();
  const addr = await router.getAddress();

  const onChainOwner = await router.owner();
  const onChainTreasury = await router.treasury();
  const onChainFee = await router.feeBps();
  console.log("WarpdexAggregator deployed at:", addr);
  console.log("Verified state -> owner:", onChainOwner, "treasury:", onChainTreasury, "feeBps:", onChainFee.toString());
}

main().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
