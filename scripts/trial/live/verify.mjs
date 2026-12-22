// Independent checks on chain data: pure functions over JSON-RPC answers, frozen into each run.
// A header must hash to its own `hash`; receipts must rebuild the header's receiptsRoot; logs must
// be covered by the header bloom; account and storage reads must match a Merkle proof against the
// header's stateRoot. `canonical` projects an answer onto the fields these checks commit to, so two
// honest clients that add or omit informational fields still compare equal.
import { rlp } from "../tx.mjs";
import { keccak256 } from "./keccak.mjs";

const strip = (h) => String(h ?? "").replace(/^0x/, "").toLowerCase();
const bytes = (h) => { if (Buffer.isBuffer(h)) return h; const s = strip(h); return Buffer.from(s.length % 2 ? "0" + s : s, "hex"); };
const qty = (h) => BigInt(h ?? 0);
const hex = (buf) => "0x" + Buffer.from(buf).toString("hex");
const quantity = (h) => (h === undefined || h === null ? h : "0x" + qty(h).toString(16));
const lower = (h) => (typeof h === "string" ? h.toLowerCase() : h);

// Header fields in consensus order. The first fifteen are in every header; the rest were added by
// forks and are encoded only when the client returns them.
const HEADER_BASE = [
  ["parentHash", "b"], ["sha3Uncles", "b"], ["miner", "b"], ["stateRoot", "b"], ["transactionsRoot", "b"],
  ["receiptsRoot", "b"], ["logsBloom", "b"], ["difficulty", "q"], ["number", "q"], ["gasLimit", "q"],
  ["gasUsed", "q"], ["timestamp", "q"], ["extraData", "b"], ["mixHash", "b"], ["nonce", "b"],
];
const HEADER_FORKS = [
  ["baseFeePerGas", "q"], ["withdrawalsRoot", "b"], ["blobGasUsed", "q"], ["excessBlobGas", "q"],
  ["parentBeaconBlockRoot", "b"], ["requestsHash", "b"],
];

export function headerHash(block) {
  const value = ([f, kind]) => (kind === "q" ? qty(block[f]) : bytes(block[f]));
  const present = [];
  for (const field of HEADER_FORKS) {
    if (block[field[0]] === undefined || block[field[0]] === null) break;
    present.push(field);
  }
  return hex(keccak256(rlp([...HEADER_BASE, ...present].map(value))));
}

// A header is self-consistent when it hashes to its own hash and carries the number asked for.
export function checkHeader(block, number) {
  if (!block || typeof block !== "object") return "no block";
  if (number !== undefined && qty(block.number) !== BigInt(number)) return `number ${block.number}, wanted ${number}`;
  const h = headerHash(block);
  return h === lower(block.hash) ? null : `header hashes to ${h}, not ${block.hash}`;
}

// Consecutive headers, lowest first, must each name the previous one as parent.
export function checkParentChain(headers) {
  for (let i = 1; i < headers.length; i++) {
    if (qty(headers[i].number) !== qty(headers[i - 1].number) + 1n) return `gap after block ${Number(qty(headers[i - 1].number))}`;
    if (lower(headers[i].parentHash) !== lower(headers[i - 1].hash)) return `block ${Number(qty(headers[i].number))} does not link to its parent`;
  }
  return null;
}

// ---------- logs bloom ----------
export function bloomAdd(bloom, item) {
  const h = keccak256(bytes(item));
  for (let i = 0; i < 6; i += 2) {
    const bit = ((h[i] << 8) | h[i + 1]) & 2047;
    bloom[255 - (bit >> 3)] |= 1 << (bit & 7);
  }
}
export function bloomOf(logs) {
  const bloom = Buffer.alloc(256);
  for (const l of logs) { bloomAdd(bloom, l.address); for (const t of l.topics) bloomAdd(bloom, t); }
  return bloom;
}
export function bloomHas(bloomHex, item) {
  const probe = Buffer.alloc(256);
  bloomAdd(probe, item);
  const bloom = bytes(bloomHex);
  return probe.every((b, i) => (bloom[i] & b) === b);
}
// Whether a block's bloom admits a log matching `filter` ({address, topics}), as eth_getLogs reads it.
export function bloomAdmits(bloomHex, filter) {
  const addresses = [filter.address ?? []].flat();
  if (addresses.length && !addresses.some((a) => bloomHas(bloomHex, a))) return false;
  for (const t of filter.topics ?? []) {
    if (t === null) continue;
    if (![t].flat().some((x) => bloomHas(bloomHex, x))) return false;
  }
  return true;
}

// ---------- receipts and the receipts trie ----------
// The consensus encoding of a receipt. OP Stack deposit receipts (type 0x7e) carry the deposit
// nonce and receipt version once the client reports them.
export function encodeReceipt(r) {
  const status = r.root ? bytes(r.root) : qty(r.status);
  const logs = r.logs.map((l) => [bytes(l.address), l.topics.map(bytes), bytes(l.data)]);
  const fields = [status, qty(r.cumulativeGasUsed), bytes(r.logsBloom), logs];
  const type = Number(qty(r.type ?? "0x0"));
  if (type === 0x7e && r.depositReceiptVersion != null) fields.push(qty(r.depositNonce), qty(r.depositReceiptVersion));
  const body = rlp(fields);
  return type === 0 ? body : Buffer.concat([Buffer.from([type]), body]);
}

const nibbles = (buf) => { const out = []; for (const b of buf) out.push(b >> 4, b & 15); return out; };
const hexPrefix = (nibs, leaf) => {
  const flag = (leaf ? 2 : 0) + (nibs.length % 2);
  const all = nibs.length % 2 ? [flag, ...nibs] : [flag, 0, ...nibs];
  const out = Buffer.alloc(all.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = (all[2 * i] << 4) | all[2 * i + 1];
  return out;
};
// A child is embedded when its encoding is under 32 bytes, and referenced by hash otherwise.
const ref = (node) => { const enc = rlp(node); return enc.length < 32 ? node : keccak256(enc); };

function trieNode(items, depth) {
  if (items.length === 1) return [hexPrefix(items[0].key.slice(depth), true), items[0].value];
  let common = 0;
  for (;;) {
    const n = items[0].key[depth + common];
    if (n === undefined || !items.every((it) => it.key[depth + common] === n)) break;
    common++;
  }
  if (common) return [hexPrefix(items[0].key.slice(depth, depth + common), false), ref(trieNode(items, depth + common))];
  const branch = Array.from({ length: 16 }, () => Buffer.alloc(0));
  let value = Buffer.alloc(0);
  for (let n = 0; n < 16; n++) {
    const group = items.filter((it) => it.key[depth] === n);
    if (group.length) branch[n] = ref(trieNode(group, depth + 1));
  }
  const terminal = items.find((it) => it.key.length === depth);
  if (terminal) value = terminal.value;
  return [...branch, value];
}

// Root of the trie keyed by rlp(index), as transactionsRoot and receiptsRoot are built.
export function orderedTrieRoot(values) {
  if (!values.length) return hex(keccak256(rlp(Buffer.alloc(0))));
  const items = values.map((value, i) => ({ key: nibbles(rlp(BigInt(i))), value }));
  return hex(keccak256(rlp(trieNode(items, 0))));
}

// Receipts of one block, in transaction order, must rebuild the header's receiptsRoot, each must
// carry its own bloom, and the header bloom must be their union.
export function checkReceipts(header, receipts) {
  if (!Array.isArray(receipts)) return "no receipts";
  const root = orderedTrieRoot(receipts.map(encodeReceipt));
  if (root !== lower(header.receiptsRoot)) return `receipts rebuild root ${root}, header has ${header.receiptsRoot}`;
  const union = Buffer.alloc(256);
  for (const r of receipts) {
    if (lower(r.blockHash) !== lower(header.hash)) return `receipt ${r.transactionHash} names block ${r.blockHash}`;
    const own = bloomOf(r.logs);
    if (!own.equals(bytes(r.logsBloom))) return `receipt ${r.transactionHash} bloom does not match its logs`;
    for (let i = 0; i < 256; i++) union[i] |= own[i];
  }
  return union.equals(bytes(header.logsBloom)) ? null : "header bloom is not the union of receipt blooms";
}

// Logs from verified receipts that match an eth_getLogs filter.
export function logsMatching(receipts, filter) {
  const addresses = [filter.address ?? []].flat().map(lower);
  const topics = filter.topics ?? [];
  return receipts.flatMap((r) => r.logs).filter((l) =>
    (!addresses.length || addresses.includes(lower(l.address))) &&
    topics.every((t, i) => t === null || [t].flat().map(lower).includes(lower(l.topics[i]))));
}

// ---------- Merkle proofs (eth_getProof) ----------
export function rlpDecode(buf) {
  const [item, rest] = decodeAt(Buffer.from(buf), 0);
  if (rest !== buf.length) throw new Error("trailing bytes");
  return item;
}
function decodeAt(b, i) {
  const p = b[i];
  if (p < 0x80) return [b.subarray(i, i + 1), i + 1];
  const long = (base) => { const n = p - base; return [Number(BigInt("0x" + (b.subarray(i + 1, i + 1 + n).toString("hex") || "0"))), 1 + n]; };
  if (p < 0xb8) return [b.subarray(i + 1, i + 1 + p - 0x80), i + 1 + p - 0x80];
  if (p < 0xc0) { const [len, h] = long(0xb7); return [b.subarray(i + h, i + h + len), i + h + len]; }
  const [len, h] = p < 0xf8 ? [p - 0xc0, 1] : long(0xf7);
  const end = i + h + len, out = [];
  for (let j = i + h; j < end;) { const [item, next] = decodeAt(b, j); out.push(item); j = next; }
  return [out, end];
}

// Walks a proof from `root` along keccak(key) and returns the stored value (empty when the proof
// shows the key is absent), or throws when a node does not hash to its parent's reference.
export function proofValue(root, key, proof) {
  const path = nibbles(keccak256(key));
  const absent = Buffer.alloc(0);
  let want = bytes(root), depth = 0, next = 0, node = null;
  for (;;) {
    if (!node) {
      if (next >= proof.length) throw new Error("proof ends early");
      const enc = bytes(proof[next++]);
      if (!keccak256(enc).equals(want)) throw new Error(`proof node at depth ${depth} does not match its reference`);
      node = rlpDecode(enc);
    }
    let child;
    if (node.length === 17) {
      if (depth === path.length) return node[16];
      child = node[path[depth++]];
    } else {
      const nibs = nibbles(node[0]);
      const rest = nibs[0] & 1 ? nibs.slice(1) : nibs.slice(2);
      const target = path.slice(depth, depth + rest.length);
      if (rest.length !== target.length || rest.some((n, i) => n !== target[i])) return absent;
      depth += rest.length;
      if (nibs[0] >= 2) return depth === path.length ? node[1] : absent;
      child = node[1];
    }
    if (Array.isArray(child)) { node = child; continue; }
    if (!child.length) return absent;
    want = child;
    node = null;
  }
}

// The balance, and the storage values asked for, proven against `stateRoot`. Returns null when a
// proof is missing or does not verify.
export function provenAccount(stateRoot, address, proof) {
  try {
    const account = proofValue(stateRoot, bytes(address), proof.accountProof);
    const [nonce, balance, storageRoot] = account.length ? rlpDecode(account) : [Buffer.alloc(0), Buffer.alloc(0), bytes("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421")];
    const storage = {};
    for (const s of proof.storageProof ?? []) {
      const slot = Buffer.from(strip(s.key).padStart(64, "0"), "hex");
      const v = proofValue(storageRoot, slot, s.proof);
      storage[hex(slot)] = "0x" + (v.length ? rlpDecode(v).toString("hex") : "").padStart(64, "0");
    }
    return { nonce: quantity(hex(nonce) === "0x" ? "0x0" : hex(nonce)), balance: quantity(balance.length ? hex(balance) : "0x0"), storage };
  } catch {
    return null;
  }
}

// ---------- canonical answers ----------
const canonLog = (l) => ({
  address: lower(l.address), topics: l.topics.map(lower), data: lower(l.data),
  blockNumber: quantity(l.blockNumber), blockHash: lower(l.blockHash), transactionHash: lower(l.transactionHash),
  transactionIndex: quantity(l.transactionIndex), logIndex: quantity(l.logIndex),
});
const sortLogs = (logs) => [...logs].sort((a, b) => Number(qty(a.blockNumber) - qty(b.blockNumber)) || Number(qty(a.logIndex) - qty(b.logIndex)));

export function canonical(method, result) {
  if (result === null || result === undefined) return result;
  if (method === "eth_getLogs" && Array.isArray(result)) return sortLogs(result).map(canonLog);
  if (method === "eth_getStorageAt" && typeof result === "string") return "0x" + strip(result).padStart(64, "0");
  if (method === "eth_getBalance" && typeof result === "string") return quantity(result);
  if (method === "eth_getBlockByNumber" && typeof result === "object") {
    const out = {};
    for (const [f, kind] of [...HEADER_BASE, ...HEADER_FORKS]) if (result[f] !== undefined && result[f] !== null) out[f] = kind === "q" ? quantity(result[f]) : lower(result[f]);
    out.hash = lower(result.hash);
    out.transactions = (result.transactions ?? []).map((t) => lower(typeof t === "string" ? t : t.hash));
    return out;
  }
  if (method === "eth_getTransactionReceipt" && typeof result === "object") {
    return {
      transactionHash: lower(result.transactionHash), transactionIndex: quantity(result.transactionIndex),
      blockHash: lower(result.blockHash), blockNumber: quantity(result.blockNumber), type: quantity(result.type ?? "0x0"),
      status: quantity(result.status), root: lower(result.root), cumulativeGasUsed: quantity(result.cumulativeGasUsed),
      logsBloom: lower(result.logsBloom), logs: result.logs.map(canonLog),
    };
  }
  return typeof result === "string" ? lower(result) : result;
}
