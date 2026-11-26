#!/usr/bin/env python3
"""AevumFlow AI-agent demo client — x402 payment flow on QDay Aevum.

An AI agent with NO gas token and NO API key pays for an API resource:

  1. GET /invoices/:id          -> 402 Payment Required + EIP-712 requirements
  2. Agent signs SettleAuth with its prepaid-balance key (no tQDAY needed)
  3. Retry with X-PAYMENT header -> server relays settle on-chain
  4. Response carries the on-chain receipt + explorer link

Env:
  AGENT_KEY      agent's private key (holds prepaid tUSD8 balance in AevumFlow)
  API_URL        http://127.0.0.1:8801
  INVOICE_ID     invoice to pay
"""
import base64, json, os, sys, time
from eth_account import Account
from eth_account.messages import encode_defunct
import requests

API = os.environ.get("API_URL", "http://127.0.0.1:8801")
AGENT_KEY = os.environ.get("AGENT_KEY")
if not AGENT_KEY:
    sys.exit("AGENT_KEY required")
acct = Account.from_key(AGENT_KEY)
addr = acct.address
print(f"agent: {addr}")

S = requests.Session()

# ---- 1. first request -> 402 with payment requirements
r = S.get(f"{API}/invoices/{os.environ.get('INVOICE_ID', '1')}")
print(f"GET -> {r.status_code}")
if r.status_code == 402:
    req402 = r.json()["accepts"][0]
    extra = req402["extra"]
    print(f"402 Payment Required: max {int(req402['maxAmountRequired'])/1e6} tUSD8")
else:
    print(json.dumps(r.json(), indent=2)[:400]); sys.exit(0)

# ---- 2. build EIP-712 SettleAuth and sign
domain = extra["domain"]
types = {"SettleAuth": [
    {"name": "invoiceId", "type": "uint256"},
    {"name": "payer", "type": "address"},
    {"name": "amount", "type": "uint256"},
    {"name": "nonce", "type": "uint256"},
    {"name": "deadline", "type": "uint256"},
]}
nonce = int(extra["suggestedNonce"])
deadline = int(extra["suggestedDeadline"])
msg = {
    "invoiceId": int(r.json()["invoice"]["id"]),
    "payer": addr,
    "amount": int(req402["maxAmountRequired"]),
    "nonce": nonce,
    "deadline": deadline,
}
signed = acct.sign_typed_data(full_message={"types": types, "primaryType": "SettleAuth", "domain": domain, "message": msg})
print(f"signed SettleAuth: invoice {msg['invoiceId']}, amount {msg['amount']}, nonce {nonce}")

# ---- 3. paid retry with X-PAYMENT
payment = base64.b64encode(json.dumps({
    "auth": {k: (str(v) if isinstance(v, int) else v) for k, v in msg.items()},
    "signature": {"v": signed["v"], "r": hex(signed["r"]), "s": hex(signed["s"])},
}).encode()).decode()

r2 = S.post(f"{API}/invoices/{msg['invoiceId']}/settle", headers={"X-PAYMENT": payment})
print(f"POST settle -> {r2.status_code}")
out = r2.json()
print(json.dumps(out, indent=2)[:800])
if r2.status_code == 200 and out.get("paid"):
    print(f"\nPAID ON-CHAIN ✓  status: {out.get('status')}  tx: {out['explorer']}")
