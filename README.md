# AevumFlow — x402-Native Invoice Payments for AI Agents on QDay Aevum

**Track:** Invoice Payments × Native AI Assistants · **Chain:** QDay Aevum Testnet (44005)

AevumFlow is an on-chain invoice escrow purpose-built for the agent-led economy:
merchants issue invoices in tUSD8, and AI agents pay them **without API keys,
without subscriptions, and without holding any gas token** — one EIP-712
signature per payment, relayed by the merchant's API, settled on QDay Aevum.

## Why this matters on Aevum specifically

QDay Aevum's Phase 1.5 payment layer (x402 facilitator, stablecoin paymaster,
agent wallets) targets machine-to-machine payments. AevumFlow composes those
ideas into the invoicing primitive every business actually uses:

| Pain today | AevumFlow |
|---|---|
| Agents need gas tokens per request | Prepaid tUSD8 balance + relayer pays tQDAY gas |
| API-key billing is not agent-native | HTTP 402 carries payment requirements inline (x402 pattern) |
| Approve-front-running risk | No token approvals for the agent path — signature-scoped single-use intents |
| Invoices are off-chain PDFs | Invoices, payments, receipts and fees are on-chain events |
| Payer has no protection | Escrow with a `deliverBy` refund window; after it lapses settlement finalizes permissionlessly |

## Architecture

```
Merchant ──createInvoice──┐
                          ▼
                 ┌─────────────────┐        402 + EIP-712 requirements
                 │  AevumFlow API  │◀───────────────────────────────  AI Agent
                 │  (this repo)    │                                   │
                 └───────┬─────────┘      X-PAYMENT: signed SettleAuth │
                         │ settleWithSignature(auth, v, r, s)          │ (prepaid
                         ▼                                             │  balance,
        ┌──────────────────────────────┐                               │  no gas)
        │ AevumFlow.sol on Aevum (44005)│◀──────────────────────────────┘
        │  escrow · receipts · fees    │
        └──────────────┬───────────────┘
                       ▼
             tUSD8 (0x4565…3483, 6 decimals)
```

- **`src/AevumFlow.sol`** — invoice registry + escrow + receipts + protocol fee (capped 5%) + EIP-712 `SettleAuth` settlement with nonces/replay protection. Shanghai-EVM clean (no TSTORE/MCOPY), storage reentrancy guard, legacy-tx friendly.
- **`app/server.js`** — the x402 API: `GET /invoices/:id` answers `402` with payment requirements; `POST /invoices/:id/settle` with `X-PAYMENT` verifies the signature server-side, relays `settleWithSignature`, returns the on-chain receipt.
- **`app/agent_demo.py`** — the AI-agent client: fetch 402 → sign → retry → verify receipt.

## Payment paths

1. **Direct** — payer approves AevumFlow for tUSD8 and calls `payInvoice(id, amount)`.
2. **Prepaid balance** — `deposit(amount)` once, then `payInvoiceFromBalance(id, amount)`.
3. **Gasless agent (x402)** — agent deposits once, then per payment signs `SettleAuth(invoiceId, payer, amount, nonce, deadline)`; any relayer submits `settleWithSignature`. Nonce is single-use, deadline time-bounds the intent, and the signature binds to this exact invoice and amount.

## Escrow semantics

- `Open → Funded` when fully paid; funds sit in the contract, not the merchant.
- **Before `deliverBy`:** payer may `refund` their contribution; only the issuer may `settle`.
- **After `deliverBy`:** refund right lapses and *anyone* may `settle` — no stuck invoices.
- Protocol fee (1% default, hard cap 5%) is taken at settlement; everything else goes to the issuer.

## Deployed on QDay Aevum Testnet

- Chain ID `44005` · RPC `https://rpc-test.qday.info` · Explorer `https://explorer-test.qday.info`
- tUSD8: `0x456569838f1d43009A91ebA4263147Afd7233483` (6 decimals)
- **AevumFlow: `0x940DFb22553e4AC94C2ceA65f2cc8b46229C532c`** ([explorer](https://explorer-test.qday.info/address/0x940DFb22553e4AC94C2ceA65f2cc8b46229C532c))

## Proven end-to-end on Aevum Testnet

| Step | Tx / result |
|---|---|
| Operator funds agent's prepaid balance (`depositFor`) | `0x72fb232a6c41736c1764ca7cc52ea8d1ba6ab3f3b7b96b2254b4b91a34fa8a4e` |
| Merchant creates invoice #1 (1.5 tUSD8) | `0xe1a554b2cfa1289ea294d6a0ec1789b5e4c451a7da31a283c0182a06b1268afe` |
| Agent `GET /invoices/1` | `402 Payment Required` + EIP-712 requirements |
| Agent signs `SettleAuth` (no gas, no approval) | off-chain, ~50 ms |
| Relayer submits `settleWithSignature` | `0x1ba6a61bbf4e32cf3b5eb34bde6776fe8332b18455c1b1b1f9468ec73df47b1d` → invoice **Funded** |
| Agent pays invoice #2 (1.0 tUSD8) | `0x59b0f51e84e0f60700d1b951aeeb4bd808eea444c3de9811ef9b3fc9a963a407` |
| Escrow resolves after `deliverBy` — issuer paid 0.99 tUSD8, 0.01 protocol fee | `0xd78bbb5a93af696e9a926adfa73dcb13acaab80fcfe3771a35cf843f68a2d122` → invoice **Settled** |

The agent wallet (`0x26D1…6F22`) held **zero tQDAY** for the entire flow — payments cost one signature each.

## Quick start

```bash
# contracts
forge build && forge test
forge script script/Deploy.s.sol:AevumFlowDeploy \
  --rpc-url https://rpc-test.qday.info --legacy --broadcast

# api
cd app && npm install
FLOW_ADDRESS=<deployed> PRIVATE_KEY=<relayer> npm start   # :8801

# agent demo
pip install eth-account requests
FLOW_ADDRESS=<deployed> API_URL=http://127.0.0.1:8801 \
INVOICE_ID=<id> AGENT_KEY=<agent-key-with-prepaid-balance> python3 agent_demo.py
```

Docker: `cd app && docker build -t aevumflow . && docker run -e FLOW_ADDRESS=... -e PRIVATE_KEY=... -p 8801:8801 aevumflow`

## Judging-criteria map

- **Innovation (20):** first-class x402/EIP-712 agent payment primitive on Aevum's native stablecoin; gasless by construction.
- **Technical quality (15):** Foundry suite (20 tests), replay-protected EIP-712, Shanghai-EVM compliant, legacy tx.
- **Real-world utility (15):** invoicing is the universal B2B payment primitive; agents become first-class payers.
- **Safety & controls (15):** escrow + refund window, fee cap, nonce replay protection, deadline binding, server-side signature verification before relaying.
- **UX / demo (25 combined):** one `curl` → `402` → one signed retry → on-chain receipt with explorer link.

## License

MIT
