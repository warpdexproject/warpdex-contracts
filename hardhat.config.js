const fs = require("node:fs");
const path = require("node:path");
require("@nomicfoundation/hardhat-chai-matchers");
require("@nomicfoundation/hardhat-ethers");
require("@nomicfoundation/hardhat-verify");

// Load contracts/.env into process.env cleanly (later lines in .env override earlier duplicates)
const envPath = path.join(__dirname, ".env");
if (fs.existsSync(envPath)) {
  const fromEnvFile = new Set();
  for (const line of fs.readFileSync(envPath, "utf8").split(/\r?\n/)) {
    const clean = line.trim();
    if (!clean || clean.startsWith("#")) continue;
    const eq = clean.indexOf("=");
    if (eq === -1) continue;
    const key = clean.slice(0, eq).trim();
    const val = clean.slice(eq + 1).trim().replace(/^["']|["']$/g, "");
    if (key && (!process.env[key] || fromEnvFile.has(key))) {
      process.env[key] = val;
      fromEnvFile.add(key);
    }
  }
}

function normalizePk(raw) {
  if (!raw) return null;
  const clean = raw.trim().replace(/^0x/i, "");
  if (!/^[0-9a-f]{64}$/i.test(clean) || /^0+$/.test(clean)) return null;
  return `0x${clean}`;
}

const deployerPk = normalizePk(process.env.DEPLOYER_PRIVATE_KEY);

/** @type import('hardhat/config').HardhatUserConfig */
module.exports = {
  solidity: {
    version: "0.8.24",
    settings: {
      optimizer: {
        enabled: true,
        runs: 200,
      },
      viaIR: true,
    },
  },
  networks: {
    hardhat: {
      chainId: 31337,
    },
    robinhood: {
      chainId: 4663,
      url: process.env.ROBINHOOD_RPC_URL || "https://rpc.mainnet.chain.robinhood.com",
      accounts: deployerPk ? [deployerPk] : [],
    },
  },
  etherscan: {
    apiKey: {
      robinhood: process.env.ETHERSCAN_API_KEY || "empty",
    },
    customChains: [
      {
        network: "robinhood",
        chainId: 4663,
        urls: {
          apiURL: "https://api.etherscan.io/v2/api?chainid=4663",
          browserURL: "https://robin.etherscan.io",
        },
      },
    ],
  },
  sourcify: {
    enabled: true,
  },
};
