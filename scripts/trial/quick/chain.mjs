// A made-up chain with one exact answer for every read, shared by the fake providers and the scorer. Its head comes
// from the clock alone, so no answer from a provider or from Lasso ever decides what is right.
const hex = (n) => "0x" + BigInt(n).toString(16);
const word = (n) => BigInt(n).toString(16).padStart(64, "0");
const addr = (n) => "0x" + BigInt(n).toString(16).padStart(40, "0");
export const BLOCK_MS = 2000;
const T0 = Date.parse("2026-01-01T00:00:00Z"), H0 = 30_000_000;
export const headAt = (t) => H0 + Math.floor((t - T0) / BLOCK_MS);
export const blockHash = (n) => "0x" + word(BigInt(n) * 7919n + 100n);
// A block that doesn't exist yet gets a hash no honest provider gives.
export const madeUpHash = (n) => "0x" + word(BigInt(n) * 104_729n + 3n);
const TOPIC = "0x" + word(0xddf252adn);
const txHash = (n) => "0x" + word(BigInt(n) * 1_000_003n + 7n);
const txBlock = (h) => Number((BigInt(h) - 7n) / 1_000_003n);

// The answer a provider whose head is `head` gives.
export function answer(method, p, head, chainId) {
  switch (method) {
    case "eth_chainId": return hex(chainId);
    case "net_version": return String(chainId);
    case "web3_clientVersion": return "quick-mock/1";
    case "eth_syncing": return false;
    case "eth_blockNumber": return hex(head);
    case "eth_getBalance": return hex((BigInt(head) << 24n) | (BigInt(p[0]) & 0xffffffn));
    case "eth_getTransactionCount": return hex(head);
    case "eth_call": return "0x" + word(head) + word(BigInt(/^0x[0-9a-f]+$/i.test(p[0].data ?? "") ? p[0].data : 0));
    case "eth_getBlockByNumber": {
      const n = String(p[0]).startsWith("0x") ? Number(p[0]) : head - ({ finalized: 64, safe: 32 }[p[0]] ?? 0);
      if (n > head) return null;
      return { number: hex(n), hash: blockHash(n), parentHash: blockHash(n - 1), timestamp: hex(Math.floor((T0 + (n - H0) * BLOCK_MS) / 1000)),
        nonce: "0x0000000000000000", difficulty: "0x0", totalDifficulty: "0x0", gasLimit: "0x1c9c380", gasUsed: "0x0", miner: addr(0), extraData: "0x",
        baseFeePerGas: "0x3b9aca00", logsBloom: "0x" + "0".repeat(512), transactionsRoot: blockHash(1), stateRoot: blockHash(2), receiptsRoot: blockHash(3),
        sha3Uncles: blockHash(4), mixHash: blockHash(5), size: "0x200", transactions: [], uncles: [], withdrawals: [], withdrawalsRoot: blockHash(6) };
    }
    case "eth_getTransactionReceipt": {
      const n = txBlock(p[0]);
      if (n > head) return null;
      return { transactionHash: p[0], transactionIndex: "0x0", blockHash: blockHash(n), blockNumber: hex(n), from: addr(1), to: addr(2), cumulativeGasUsed: "0x5208",
        gasUsed: "0x5208", effectiveGasPrice: "0x3b9aca07", contractAddress: null, logs: [], logsBloom: "0x" + "0".repeat(512), status: "0x1", type: "0x2" };
    }
    case "eth_getLogs": {
      const { fromBlock, toBlock, address } = p[0], out = [];
      for (let n = Number(fromBlock); n <= Math.min(Number(toBlock), head); n++) {
        out.push({ address, topics: [TOPIC], data: hex(n), blockNumber: hex(n), blockHash: blockHash(n), transactionHash: txHash(n),
          transactionIndex: "0x0", logIndex: "0x0", removed: false });
      }
      return out;
    }
    default: return undefined;
  }
}

// The next read and a check of its answer. ok(x) is true, or why the answer isn't right: "stale" for a block more than
// one behind the newest when the read was asked, "future" for a block past the newest when the answer arrived, and
// "wrong" otherwise.
export function makeRead(method, r) {
  const now = headAt(Date.now()), a = Math.floor(r() * 0xffff00) + 1;
  const fresh = (got) => (got > headAt(Date.now()) ? "future" : got >= now - 1 ? true : "stale");
  switch (method) {
    case "eth_blockNumber":
      return { method, params: [], ok: (x) => (typeof x === "string" ? fresh(Number(x)) : "wrong") };
    case "eth_getBalance":
      return { method, params: [addr(a), "latest"], ok: (x) => { const v = BigInt(x); return (v & 0xffffffn) === BigInt(a) ? fresh(Number(v >> 24n)) : "wrong"; } };
    case "eth_call":
      return { method, params: [{ to: addr(0xc0de), data: "0x" + word(a) }, "latest"],
        ok: (x) => (x.length === 130 && BigInt("0x" + x.slice(66)) === BigInt(a) ? fresh(Number(BigInt(x.slice(0, 66)))) : "wrong") };
    case "eth_getBlockByNumber":
      return { method, params: ["latest", false], ok: (x) => { if (!x) return "wrong"; const n = Number(x.number), f = fresh(n); return f !== true ? f : x.hash === blockHash(n) || "wrong"; } };
    case "eth_getTransactionReceipt": {
      const n = now - 5 - Math.floor(r() * 2000);
      return { method, params: [txHash(n)], ok: (x) => (!!x && Number(x.blockNumber) === n && x.blockHash === blockHash(n)) || "wrong" };
    }
    case "eth_getLogs": {
      const to = now - 2, from = to - 9;
      return { method, params: [{ address: addr(0xc0de), topics: [TOPIC], fromBlock: hex(from), toBlock: hex(to) }],
        ok: (x) => (Array.isArray(x) && x.length === 10 && x.every((l, i) => Number(l.blockNumber) === from + i && l.blockHash === blockHash(from + i))) || "wrong" };
    }
  }
}
