// A small deterministic chain for mock runs and tests: linked headers that hash to themselves,
// receipts that rebuild each receiptsRoot, and Transfer logs from the given addresses. Every mock
// built with the same settings serves the same chain. With `segment`, every block numbered a multiple
// of it starts a new run with a made-up parent hash, so a chain with a realistic head is built only
// near the blocks asked for; parent links hold within a segment.
import { headerHash, bloomOf, encodeReceipt, orderedTrieRoot } from "./verify.mjs";
import { keccak256 } from "./keccak.mjs";

const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const h32 = (...parts) => "0x" + keccak256(Buffer.from(parts.join("|"))).toString("hex");
const q = (n) => "0x" + BigInt(n).toString(16);
const word = (n) => "0x" + BigInt(n).toString(16).padStart(64, "0");

export function mockChain({ head0 = 5000, blockMs = 12000, finalityDepth = 64, addresses = ["0x" + "11".repeat(20)], started = Date.now(), segment = Infinity } = {}) {
  const blocks = new Map();
  const txIndex = new Map();
  const head = () => head0 + Math.floor((Date.now() - started) / blockMs);

  function build(n, parentHash) {
    const receipts = [];
    let cumulative = 0, logIndex = 0;
    const txs = [];
    for (let i = 0; i < 1 + (n % 3); i++) {
      const tx = h32("tx", n, i);
      txs.push(tx);
      cumulative += 21000 + 1000 * i;
      const logs = [];
      for (let j = 0; j < (n + i) % 3; j++) {
        logs.push({ address: addresses[(n + i + j) % addresses.length], topics: [TRANSFER, word(n), word(i * 10 + j)], data: word(n * 1000 + i * 10 + j), logIndex: q(logIndex++), transactionIndex: q(i), transactionHash: tx, blockNumber: q(n), removed: false });
      }
      receipts.push({ transactionHash: tx, transactionIndex: q(i), blockNumber: q(n), status: "0x1", type: "0x2", cumulativeGasUsed: q(cumulative), gasUsed: q(21000 + 1000 * i), logs, logsBloom: "0x" + bloomOf(logs).toString("hex") });
    }
    const union = Buffer.alloc(256);
    for (const r of receipts) Buffer.from(r.logsBloom.slice(2), "hex").forEach((b, k) => { union[k] |= b; });
    const header = {
      parentHash, sha3Uncles: "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347", miner: "0x" + "00".repeat(20),
      stateRoot: h32("state", n), transactionsRoot: h32("txs", n), receiptsRoot: orderedTrieRoot(receipts.map(encodeReceipt)),
      logsBloom: "0x" + union.toString("hex"), difficulty: "0x0", number: q(n), gasLimit: q(30_000_000), gasUsed: q(cumulative), timestamp: q(1_700_000_000 + n * 12),
      extraData: "0x", mixHash: h32("mix", n), nonce: "0x0000000000000000", baseFeePerGas: q(1_000_000_000), withdrawalsRoot: h32("w", n),
      blobGasUsed: "0x0", excessBlobGas: "0x0", parentBeaconBlockRoot: h32("beacon", n),
    };
    header.hash = headerHash(header);
    for (const r of receipts) { r.blockHash = header.hash; for (const l of r.logs) l.blockHash = header.hash; }
    txs.forEach((tx, i) => txIndex.set(tx, [n, i]));
    return { header: { ...header, size: q(1000), transactions: txs, uncles: [] }, receipts };
  }
  function block(n) {
    if (n < 0) return null;
    const first = (k) => k === 0 || (segment !== Infinity && k % segment === 0);
    let from = n;
    while (!first(from) && !blocks.has(from - 1)) from--;
    for (let k = from; k <= n; k++) if (!blocks.has(k)) blocks.set(k, build(k, k === 0 ? "0x" + "00".repeat(32) : first(k) ? h32("segment", k) : blocks.get(k - 1).header.hash));
    return blocks.get(n);
  }
  const resolve = (tag) => (tag === "latest" ? head() : tag === "finalized" || tag === "safe" ? head() - finalityDepth : Number(BigInt(tag)));

  return {
    head,
    methods: new Set(["eth_blockNumber", "eth_getBlockByNumber", "eth_getBlockReceipts", "eth_getTransactionReceipt", "eth_getLogs"]),
    answer(method, params) {
      if (method === "eth_blockNumber") return q(head());
      if (method === "eth_getBlockByNumber") { const n = resolve(params[0]); return n > head() ? null : block(n).header; }
      if (method === "eth_getBlockReceipts") { const n = resolve(params[0]); return n > head() ? null : block(n).receipts; }
      if (method === "eth_getTransactionReceipt") { const at = txIndex.get(String(params[0]).toLowerCase()); return at ? block(at[0]).receipts[at[1]] : null; }
      if (method === "eth_getLogs") {
        const f = params[0];
        const from = resolve(f.fromBlock ?? "latest"), to = resolve(f.toBlock ?? "latest");
        const addrs = [f.address ?? []].flat().map((a) => a.toLowerCase());
        const out = [];
        for (let n = from; n <= Math.min(to, head()); n++) {
          for (const r of block(n).receipts) for (const l of r.logs) {
            if (addrs.length && !addrs.includes(l.address)) continue;
            if ((f.topics ?? []).some((t, i) => t !== null && ![t].flat().includes(l.topics[i]))) continue;
            out.push(l);
          }
        }
        return out;
      }
      throw new Error(`mock chain does not serve ${method}`);
    },
  };
}
