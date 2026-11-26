// AevumFlow — x402-native invoice payment API on QDay Aevum Testnet (chain 44005)
//
// Flow (one end-to-end payment flow):
//   1. Merchant creates an invoice on-chain (POST /invoices).
//   2. Client (human or AI agent) GETs /invoices/:id.
//      - If unpaid, the API answers HTTP 402 Payment Required with EIP-712
//        payment requirements (x402-style: payment happens inside the request
//        exchange, no API keys, no subscriptions).
//   3. The AI agent signs a SettleAuth intent with its prepaid balance key and
//      retries with the X-PAYMENT header.
//   4. This server relays settleWithSignature on-chain (the agent never needs
//      tQDAY gas — only a signature), then returns the on-chain receipt.
//
// Env:
//   RPC_URL          https://rpc-test.qday.info
//   PRIVATE_KEY      relayer key (needs tQDAY gas; also acts as merchant for demo)
//   FLOW_ADDRESS     deployed AevumFlow contract
//   TUSD8_ADDRESS    0x456569838f1d43009A91ebA4263147Afd7233483
//   PORT             default 8801
import "dotenv/config";
import { createServer } from "node:http";
import { privateKeyToAccount } from "viem/accounts";
import {
  createPublicClient, createWalletClient, http, parseAbi, formatUnits, getAddress, decodeEventLog,
} from "viem";

const RPC = process.env.RPC_URL || "https://rpc-test.qday.info";
const TUSD8 = getAddress(process.env.TUSD8_ADDRESS || "0x456569838f1d43009A91ebA4263147Afd7233483");
const FLOW = getAddress(process.env.FLOW_ADDRESS || "");
const PORT = Number(process.env.PORT || 8801);
const CHAIN_ID = 44005;

if (!process.env.PRIVATE_KEY) { console.error("PRIVATE_KEY required"); process.exit(1); }
if (!FLOW) { console.error("FLOW_ADDRESS required"); process.exit(1); }

const chain = {
  id: CHAIN_ID,
  name: "QDay Aevum",
  nativeCurrency: { name: "tQDAY", symbol: "tQDAY", decimals: 18 },
  rpcUrls: { default: { http: [RPC] } },
};

const publicClient = createPublicClient({ chain, transport: http(RPC) });

const abi = parseAbi([
  "function createInvoice(uint96 amount, address payer, uint64 deliverBy, bytes32 ref) returns (uint256)",
  "function invoices(uint256) view returns (uint96 amount, address issuer, address payer, uint64 createdAt, uint64 deliverBy, bytes32 ref, uint8 status)",
  "function statusOf(uint256) view returns (uint8)",
  "function paidAmount(uint256) view returns (uint256)",
  "function receipts(uint256) view returns (address payer, uint96 amount, uint64 paidAt)",
  "function balances(address) view returns (uint256)",
  "function quote(uint256) view returns (uint256 remaining, uint256 fee, uint256 issuerReceives)",
  "function currentNonce(address) view returns (uint256)",
  "function settleDigest(uint256, address, uint96, uint256, uint256) view returns (bytes32)",
  "function settleWithSignature((uint256 invoiceId, address payer, uint96 amount, uint256 nonce, uint256 deadline) a, uint8 v, bytes32 r, bytes32 s)",
  "event InvoiceCreated(uint256 indexed id, address indexed issuer, address indexed payer, uint256 amount, uint64 deliverBy, bytes32 ref)",
  "event InvoiceFunded(uint256 indexed id, address indexed payer, uint256 amount, uint256 totalPaid)",
  "event InvoiceSettled(uint256 indexed id, address indexed issuer, uint256 issuerAmount, uint256 fee)",
]);

const relayer = createWalletClient({
  chain,
  account: privateKeyToAccount(process.env.PRIVATE_KEY),
  transport: http(RPC),
});

const STATUS = ["None", "Open", "Funded", "Settled", "Refunded", "Canceled"];

function json(res, code, body) {
  const data = JSON.stringify(body, null, 2);
  res.writeHead(code, { "content-type": "application/json", "content-length": Buffer.byteLength(data) });
  res.end(data);
}

async function readBody(req) {
  let raw = "";
  for await (const c of req) raw += c;
  try { return raw ? JSON.parse(raw) : {}; } catch { return null; }
}

// Decode the x402 X-PAYMENT header: base64(JSON{auth, signature})
function decodePayment(header) {
  const hex32 = (x) => {
    if (typeof x === "string" && x.startsWith("0x")) return x.slice(2).padStart(64, "0");
    return BigInt(x).toString(16).padStart(64, "0");
  };
  try {
    const raw = Buffer.from(header, "base64").toString("utf8");
    const p = JSON.parse(raw);
    return {
      auth: {
        invoiceId: BigInt(p.auth.invoiceId),
        payer: getAddress(p.auth.payer),
        amount: BigInt(p.auth.amount),
        nonce: BigInt(p.auth.nonce),
        deadline: BigInt(p.auth.deadline),
      },
      v: Number(p.signature.v),
      r: "0x" + hex32(p.signature.r),
      s: "0x" + hex32(p.signature.s),
    };
  } catch { return null; }
}

async function getInvoice(id) {
  const [amount, issuer, payer, createdAt, deliverBy, ref, status] =
    await publicClient.readContract({ address: FLOW, abi, functionName: "invoices", args: [BigInt(id)] });
  const paid = await publicClient.readContract({ address: FLOW, abi, functionName: "paidAmount", args: [BigInt(id)] });
  return { id: Number(id), amount: amount.toString(), paid: paid.toString(), issuer, payer,
           createdAt: Number(createdAt), deliverBy: Number(deliverBy), ref, status: STATUS[status] };
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  try {
    // ---- health
    if (url.pathname === "/health") {
      const block = await publicClient.getBlockNumber();
      return json(res, 200, { ok: true, chainId: CHAIN_ID, block: Number(block), flow: FLOW, relayer: relayer.account.address });
    }

    // ---- create invoice (merchant relay)
    if (url.pathname === "/invoices" && req.method === "POST") {
      const b = await readBody(req);
      if (!b || !b.amount) return json(res, 400, { error: "amount (atomic, 6 decimals) required" });
      const deliverBy = BigInt(Math.floor(Date.now() / 1000) + Number(b.deliverInSec || 86400));
      const ref = b.ref ? ("0x" + Buffer.from(b.ref).toString("hex").padEnd(64, "0").slice(0, 64)) : "0x" + "0".repeat(64);
      const hash = await relayer.writeContract({
        address: FLOW, abi, functionName: "createInvoice",
        args: [BigInt(b.amount), b.payer ? getAddress(b.payer) : "0x0000000000000000000000000000000000000000", deliverBy, ref],
      });
      const rcpt = await publicClient.waitForTransactionReceipt({ hash });
      let id = null;
      for (const l of rcpt.logs) {
        try {
          const ev = decodeEventLog({ abi, data: l.data, topics: l.topics });
          if (ev.eventName === "InvoiceCreated") id = Number(ev.args.id);
        } catch {}
      }
      return json(res, 201, { id, txHash: hash, deliverBy: Number(deliverBy) });
    }

    // ---- get invoice / x402 402 response
    let m = url.pathname.match(/^\/invoices\/(\d+)$/);
    if (m && req.method === "GET") {
      const inv = await getInvoice(m[1]);
      if (inv.status === "Open") {
        const [remaining, fee] = await publicClient.readContract({
          address: FLOW, abi, functionName: "quote", args: [BigInt(inv.id)],
        });
        const nonce = await publicClient.readContract({
          address: FLOW, abi, functionName: "currentNonce",
          args: [inv.payer !== "0x0000000000000000000000000000000000000000" ? inv.payer : relayer.account.address],
        });
        // x402-style 402: payment requirements inline
        return json(res, 402, {
          error: "Payment Required",
          accepts: [{
            scheme: "aevumflow.eip712",
            network: "qday-aevum-testnet",
            chainId: CHAIN_ID,
            maxAmountRequired: remaining.toString(),
            asset: TUSD8,
            payToContract: FLOW,
            description: `Invoice #${inv.id} from ${inv.issuer}`,
            mimeType: "application/json",
            extra: {
              domain: { name: "AevumFlow", version: "1", chainId: CHAIN_ID, verifyingContract: FLOW },
              typehash: "SettleAuth(uint256 invoiceId,address payer,uint256 amount,uint256 nonce,uint256 deadline)",
              suggestedNonce: nonce.toString(),
              suggestedDeadline: Math.floor(Date.now() / 1000) + 600,
              howToPay: "Sign SettleAuth with your prepaid-balance key, base64(JSON{auth,signature}) in X-PAYMENT, retry this request.",
            },
          }],
          invoice: inv,
        });
      }
      return json(res, 200, inv);
    }

    // ---- settle with X-PAYMENT (the paid retry)
    m = url.pathname.match(/^\/invoices\/(\d+)\/settle$/);
    if (m && req.method === "POST") {
      const pay = decodePayment(req.headers["x-payment"] || "");
      if (!pay) return json(res, 400, { error: "invalid X-PAYMENT header" });
      if (Number(pay.auth.invoiceId) !== Number(m[1])) return json(res, 400, { error: "invoiceId mismatch" });
      const digest = await publicClient.readContract({
        address: FLOW, abi, functionName: "settleDigest",
        args: [pay.auth.invoiceId, pay.auth.payer, pay.auth.amount, pay.auth.nonce, pay.auth.deadline],
      });
      const ok = await publicClient.verifyHash({ address: pay.auth.payer, hash: digest, signature: `0x${pay.r.slice(2)}${pay.s.slice(2)}${pay.v.toString(16).padStart(2, "0")}` }).catch(() => false);
      if (!ok) return json(res, 402, { error: "signature invalid", accepts: "see GET /invoices/:id" });
      const hash = await relayer.writeContract({
        address: FLOW, abi, functionName: "settleWithSignature",
        args: [pay.auth, pay.v, pay.r, pay.s],
      });
      const rcpt = await publicClient.waitForTransactionReceipt({ hash });
      const inv = await getInvoice(m[1]);
      // decode InvoiceFunded from the settle tx logs (receipts() fills only at final settle)
      let funded = null;
      for (const l of rcpt.logs) {
        try {
          const ev = decodeEventLog({ abi, data: l.data, topics: l.topics });
          if (ev.eventName === "InvoiceFunded")
            funded = { payer: ev.args.payer, amount: ev.args.amount.toString(), totalPaid: ev.args.totalPaid.toString() };
        } catch {}
      }
      return json(res, 200, {
        paid: inv.status === "Funded" || inv.status === "Settled",
        status: inv.status,
        txHash: hash,
        explorer: `https://explorer-test.qday.info/tx/${hash}`,
        invoice: inv,
        funded,
      });
    }

    // ---- receipt
    m = url.pathname.match(/^\/invoices\/(\d+)\/receipt$/);
    if (m && req.method === "GET") {
      const r = await publicClient.readContract({ address: FLOW, abi, functionName: "receipts", args: [BigInt(m[1])] });
      return json(res, 200, { payer: r[0], amount: r[1].toString(), paidAt: Number(r[2]) });
    }

    // ---- agent prepaid balance
    m = url.pathname.match(/^\/agents\/(0x[0-9a-fA-F]{40})\/balance$/);
    if (m && req.method === "GET") {
      const bal = await publicClient.readContract({ address: FLOW, abi, functionName: "balances", args: [getAddress(m[1])] });
      return json(res, 200, { address: getAddress(m[1]), balanceAtomic: bal.toString(), balance: formatUnits(bal, 6) });
    }

    return json(res, 404, { error: "not found" });
  } catch (e) {
    return json(res, 500, { error: String(e.message || e).slice(0, 300) });
  }
});

server.listen(PORT, () => console.log(`AevumFlow x402 API on :${PORT} — flow ${FLOW}, relayer ${relayer.account.address}`));
