<div align="center">
  <img src="https://avatars.githubusercontent.com/u/363115046?v=4" alt="WarpDEX Logo" width="96" height="96" />

  <h1>WarpDEX Smart Contracts</h1>

  <p><strong>Verified Multi-DEX Aggregator &amp; Atomic Fee Settlement Contracts for Robinhood Mainnet (<code>#4663</code>)</strong></p>

  <p>
    <a href="https://github.com/warpdexproject/warpdex-contracts/actions/workflows/ci.yml"><img src="https://github.com/warpdexproject/warpdex-contracts/actions/workflows/ci.yml/badge.svg" alt="Contracts CI" /></a>
    <a href="https://repo.sourcify.dev/contracts/full_match/4663/0xfD17b82C7896329De26617eC1593c05721d14513/"><img src="https://img.shields.io/badge/Sourcify-Exact%20Match%20%2360471590-10b981?style=flat-square" alt="Sourcify" /></a>
    <a href="https://robin.etherscan.io/address/0xfD17b82C7896329De26617eC1593c05721d14513#code"><img src="https://img.shields.io/badge/Etherscan-Verified-6366f1?style=flat-square" alt="Etherscan" /></a>
    <a href="https://robinhoodchain.blockscout.com/address/0xfD17b82C7896329De26617eC1593c05721d14513?tab=contract"><img src="https://img.shields.io/badge/Blockscout-Verified-0ea5e9?style=flat-square" alt="Blockscout" /></a>
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-f59e0b?style=flat-square" alt="License" /></a>
  </p>
</div>

Official portal: [https://warpdex.site](https://warpdex.site) · Execution SDK: [warpdex-agent-kit](https://github.com/warpdexproject/warpdex-agent-kit)

---

## Verified Mainnet Deployment (`#4663`)

| Field | Value |
| :--- | :--- |
| **Network** | Robinhood Chain Mainnet (`Chain ID 4663`) |
| **Contract** | `WarpdexAggregator` (`Solidity 0.8.24`, `viaIR`, optimizer `200`) |
| **Address** | `0xfD17b82C7896329De26617eC1593c05721d14513` |
| **Fee Configuration** | `20 bps` (`0.20%` default) · Hard-capped at `MAX_FEE_BPS = 100` (`1.00%`) |
| **Sourcify Verification** | [Exact Match (`60471590`)](https://repo.sourcify.dev/contracts/full_match/4663/0xfD17b82C7896329De26617eC1593c05721d14513/) |
| **Block Explorers** | [Robinhood Etherscan](https://robin.etherscan.io/address/0xfD17b82C7896329De26617eC1593c05721d14513#code) · [Blockscout](https://robinhoodchain.blockscout.com/address/0xfD17b82C7896329De26617eC1593c05721d14513?tab=contract) |

See [`deployments/robinhood-4663.json`](./deployments/robinhood-4663.json) and [`scripts/constructor-args.js`](./scripts/constructor-args.js) for full constructor parameters and approved router addresses.

---

## Supported Execution Venues & Fee Vault

`WarpdexAggregator.sol` handles atomic fee accounting (`0.20%`) across **all pair directions** (`ETH -> Token`, `Token -> ETH`, and `ERC20 <-> ERC20` such as `USDG <-> Tokenized Stocks`):

- **Pons Bonding Curve**: `buyPonsWithFee`, `sellPonsWithFee`
- **Uniswap V2 & Forks**: `buyV2WithFee`, `sellV2WithFee`, `swapV2TokenToTokenWithFee`
- **Uniswap V3 / Concentrated Pools**: `buyV3WithFee`, `sellV3WithFee`, `buyV3MultiHopWithFee`, `sellV3MultiHopWithFee`, `swapV3TokenToTokenWithFee`
- **Universal / MetaRouter Forwarding**: `executeApprovedEthSwap`, `executeApprovedTokenSell`, `executeApprovedTokenSwap` (owner-curated `approvedRouters` allowlist)
- **Treasury Fee Vault**: `withdrawFees`, `withdrawAllFees`, `withdrawTokenFees`, `withdrawAllTokenFees`, `withdrawAllTokenFeesBatch`, `getFeeTokens`

---

## Security Architecture

- **Non-Custodial**: Never holds user funds between transactions; net swap proceeds transfer directly to `recipient`.
- **Hard Fee Cap**: `MAX_FEE_BPS = 100` (`1.00%`) immutable ceiling prevents excessive fee configuration.
- **Reentrancy & Deadline Guards**: Protected via `nonReentrant` lock and `block.timestamp <= deadline`.
- **Allowance Hygiene**: Router ERC20 approvals granted inside a swap are reset to `0` immediately after execution.
- **Accounted Fee Isolation**: Excess token recovery (`rescueERC20`) cannot touch `accruedTokenFees`.

Read [SECURITY.md](./SECURITY.md) for full invariant details and disclosure guidelines.

---

## Local Development & Verification

```bash
npm install
npx hardhat compile
npx hardhat test
```

### Deploying to Robinhood Mainnet (`#4663`)

1. Copy `.env.example` to `.env` and populate `ROBINHOOD_RPC_URL`, `TREASURY_ADDRESS`, and `DEPLOYER_PRIVATE_KEY` locally *(never commit `.env`)*.
2. Run:
   ```bash
   npm run deploy:robinhood
   ```
3. Whitelist any newly launched DEX router without redeploying:
   ```js
   await aggregator.setApprovedRouter(newRouterAddress, true);
   ```

---

## Maintainer

Maintained by **warpdex** ([https://warpdex.site](https://warpdex.site)) under the [MIT License](./LICENSE).
