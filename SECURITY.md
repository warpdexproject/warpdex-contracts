# Security Policy — WarpdexAggregator (`#4663`)

## Built-In Contract Invariants

`WarpdexAggregator.sol` enforces strict on-chain protections for non-custodial swaps on Robinhood Mainnet (`Chain ID 4663`):

1. **Bounded Protocol Fee (`MAX_FEE_BPS = 100`)**: Protocol fee cannot exceed `1.00%` (currently configured at `20 bps` = `0.20%`), enforced at the Solidity contract level.
2. **Reentrancy & Deadline Protection**: Swap and withdrawal entrypoints are guarded by a `nonReentrant` lock (`_UNLOCKED` / `_LOCKED`) and explicit `block.timestamp <= deadline` checks.
3. **Zero Residual Router Allowances**: After every token swap or sell, router ERC20 allowances granted by the aggregator are reset back to `0`.
4. **Fee Ledger Isolation (`InvariantViolation`)**: `rescueERC20()` and ETH balance checks explicitly prevent withdrawing reserved `accruedFees` / `accruedTokenFees` or mixing user swap funds with treasury accounting.
5. **Two-Step Ownership Transfer**: Ownership transfers require `transferOwnership(newOwner)` followed by `acceptOwnership()` from `pendingOwner`.
6. **Router Allowlist (`approvedRouters`)**: Generic calldata forwarding functions (`executeApprovedEthSwap`, `executeApprovedTokenSell`, `executeApprovedTokenSwap`) only invoke owner-approved DEX routers and cannot target `weth` or `address(this)`.

## Secret Hygiene

- Never commit `.env` files, private keys (`DEPLOYER_PRIVATE_KEY`), or API credentials.
- Use `.env.example` as a template with empty secret fields.

## Responsible Disclosure

If you discover a potential vulnerability in `WarpdexAggregator.sol` or deployment scripts, please open a private security advisory on GitHub or contact the maintainer team via https://warpdex.site before public disclosure.
