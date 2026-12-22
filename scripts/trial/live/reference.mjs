// The independent reference for a round's requests. Each answer is checked against a commitment
// before it can serve as truth, and the strongest available check names the reference's tier:
//   header    a block whose header hashes to the hash at least two upstreams return for that number
//   receipts  receipts that rebuild a verified header's receiptsRoot (receipt reads, and log reads,
//             whose truth is every matching log in those receipts for each block whose bloom admits
//             the filter, with the range's headers linked parent to parent up to a verified top)
//   proof     a balance or storage value proven by eth_getProof against a verified stateRoot
//   agreement every upstream that answers (at least two; a refusal is not an answer) returns the
//             same canonical answer at a block with a verified header; for logs, each upstream's split
//             halves must also add up to its whole range and every log must sit in a block whose
//             bloom admits it
// The reference may ask witnesses as well as the candidates' upstreams: public upstreams the plan
// names for the reference only, which no candidate uses.
// Anything else is unverifiable. A truth that differs from every upstream's answer still stands:
// a shared omission is wrong when the receipts show it. Log split checks run beside the receipts
// truth and report every upstream whose halves or whole range conflict, whichever tier decided.
//
// Finality is never taken from a height alone. The round's anchor is the lowest finalized height
// any upstream reports, kept only when at least two upstreams return the same self-consistent
// header there; each reference then says whether its block is at or below that reported
// finalized height, above it, or unknown when there was no quorum.
import crypto from "node:crypto";
import { canonical, checkHeader, checkParentChain, checkReceipts, logsMatching, provenAccount, bloomAdmits } from "./verify.mjs";
import { isArchiveRefusal } from "./eligibility.mjs";

export const TIERS = ["header", "receipts", "proof", "agreement"];
const hex = (n) => "0x" + BigInt(n).toString(16);
const num = (h) => Number(BigInt(h));
const sha = (method, x) => crypto.createHash("sha256").update(JSON.stringify(canonical(method, x))).digest("hex");
const short = (e) => String(e?.message ?? e).slice(0, 200);

// `rpc(slug, method, params)` reaches one upstream through the reference tag. `upstreams` are the
// eligible slugs; reads that need one answer rotate their first choice by `seed`.
export function referenceBuilder({ rpc, upstreams, seed = 0, pause = async () => {} }) {
  const memo = new Map();
  const once = (key, fn) => { if (!memo.has(key)) memo.set(key, fn()); return memo.get(key); };
  const ask = async (slug, method, params) => { await pause(); try { return { slug, result: await rpc(slug, method, params) }; } catch (e) { return { slug, error: short(e), archiveRefusal: isArchiveRefusal(short(e)) }; } };
  const all = (method, params) => Promise.all(upstreams.map((u) => ask(u, method, params)));
  const rotated = (n) => upstreams.map((_, i) => upstreams[(i + seed + n) % upstreams.length]);
  // The first upstream (in rotation) whose answer passes `check`.
  const first = async (n, method, params, check) => {
    const tried = [];
    for (const u of rotated(n)) {
      const a = await ask(u, method, params);
      const bad = a.error ?? check(a.result);
      if (!bad) return { slug: u, result: a.result, tried };
      tried.push({ slug: u, error: bad, archiveRefusal: Boolean(a.archiveRefusal) });
    }
    return { tried };
  };

  // A header every answering upstream agrees on, from at least two, that hashes to itself.
  const agreedHeader = (n) => once(`agreed:${n}`, async () => {
    const answers = await all("eth_getBlockByNumber", [hex(n), false]);
    const ok = answers.filter((a) => !a.error && !checkHeader(a.result, n));
    const hashes = new Set(ok.map((a) => a.result.hash.toLowerCase()));
    const canon = new Set(ok.map((a) => sha("eth_getBlockByNumber", a.result)));
    if (ok.length >= 2 && hashes.size === 1 && answers.every((a) => a.error || ok.includes(a))) {
      return { header: ok[0].result, sameBody: canon.size === 1, answers: summarize(answers) };
    }
    return { header: null, reason: `${ok.length} self-consistent answers, ${hashes.size} distinct hashes`, answers: summarize(answers) };
  });
  // A header linked by parent hashes down from a verified `top`.
  const linkedHeaders = (from, to) => once(`linked:${from}:${to}`, async () => {
    const top = await agreedHeader(to);
    if (!top.header) return { headers: null, reason: `top block ${to}: ${top.reason}` };
    const headers = [top.header];
    for (let n = to - 1; n >= from; n--) {
      const got = await first(n, "eth_getBlockByNumber", [hex(n), false], (b) => checkHeader(b, n) ?? (b.hash.toLowerCase() === headers[0].parentHash.toLowerCase() ? null : "does not link to its child"));
      if (!got.result) return { headers: null, reason: `block ${n}: ${got.tried.map((t) => `${t.slug} ${t.error}`).join("; ")}` };
      headers.unshift(got.result);
    }
    const bad = checkParentChain(headers);
    return bad ? { headers: null, reason: bad } : { headers };
  });
  const receiptsOf = (header) => once(`receipts:${header.hash}`, async () => {
    const n = num(header.number);
    const got = await first(n, "eth_getBlockReceipts", [hex(n)], (r) => checkReceipts(header, r));
    return got.result ? { receipts: got.result, from: got.slug } : { receipts: null, reason: got.tried.map((t) => `${t.slug} ${t.error}`).join("; ") };
  });
  const anchor = () => once("anchor", async () => {
    const reported = (await all("eth_getBlockByNumber", ["finalized", false])).filter((a) => !a.error && a.result?.number);
    const heads = (await all("eth_blockNumber", [])).filter((a) => !a.error && typeof a.result === "string").map((a) => num(a.result));
    if (!reported.length) return { status: "unknown", reason: "no upstream reported a finalized block" };
    const height = Math.min(...reported.map((a) => num(a.result.number)));
    const h = await agreedHeader(height);
    if (!h.header) return { status: "unknown", height, reason: `no quorum on the header at the lowest reported finalized height: ${h.reason}` };
    const reporter = reported.find((a) => num(a.result.number) === height);
    if (reporter.result.hash?.toLowerCase() !== h.header.hash.toLowerCase()) return { status: "unknown", height, reason: `${reporter.slug} reported a finalized hash the quorum does not share` };
    return { status: "verified", height, hash: h.header.hash.toLowerCase(), reportedBy: reported.map((a) => a.slug), headLagBlocks: heads.length ? Math.max(...heads) - height : null };
  });
  const finalityOf = async (n) => {
    const a = await anchor();
    return a.status !== "verified" ? "unknown" : n <= a.height ? "at-or-below-reported-finalized" : "above-reported-finalized";
  };

  async function blockRef(n) {
    const h = await agreedHeader(n);
    if (!h.header || !h.sameBody) return { agreed: false, reason: h.header ? "upstreams disagree on the block body" : h.reason, answers: h.answers };
    return { agreed: true, tier: "header", finality: await finalityOf(n), sha: sha("eth_getBlockByNumber", h.header) };
  }

  async function receiptRef(tx) {
    const answers = await all("eth_getTransactionReceipt", [tx]);
    const found = answers.filter((a) => !a.error && a.result);
    if (!found.length) return { agreed: false, reason: "no upstream returned the receipt", answers: summarize(answers) };
    const n = num(found[0].result.blockNumber);
    const h = await agreedHeader(n);
    if (!h.header) return { agreed: false, reason: `block ${n}: ${h.reason}`, answers: summarize(answers) };
    const r = await receiptsOf(h.header);
    if (r.receipts) {
      const truth = r.receipts.find((x) => x.transactionHash.toLowerCase() === tx.toLowerCase());
      if (!truth) return { agreed: false, reason: `transaction is not in block ${n}'s verified receipts`, answers: summarize(answers) };
      if (num(truth.transactionIndex) !== r.receipts.indexOf(truth)) return { agreed: false, reason: "receipt index does not match its position", answers: summarize(answers) };
      return { agreed: true, tier: "receipts", finality: await finalityOf(n), sha: sha("eth_getTransactionReceipt", truth), answers: summarize(answers) };
    }
    return agreementRef("eth_getTransactionReceipt", answers, n, `receipts unavailable: ${r.reason}`);
  }

  async function stateRef(method, params) {
    const [address, slotOrBlock, maybeBlock] = params;
    const block = method === "eth_getStorageAt" ? maybeBlock : slotOrBlock;
    const n = num(block);
    const h = await agreedHeader(n);
    if (h.header) {
      const slots = method === "eth_getStorageAt" ? [slotOrBlock] : [];
      const got = await first(n, "eth_getProof", [address, slots, hex(n)], (p) => (provenAccount(h.header.stateRoot, address, p) ? null : "proof does not verify"));
      if (got.result) {
        const proven = provenAccount(h.header.stateRoot, address, got.result);
        const value = method === "eth_getBalance" ? proven.balance : Object.values(proven.storage)[0];
        return { agreed: true, tier: "proof", finality: await finalityOf(n), sha: sha(method, value), proofFrom: got.slug };
      }
      const answers = await all(method, params);
      return agreementRef(method, answers, n, `proof unavailable: ${got.tried.map((t) => `${t.slug} ${t.error}`).join("; ")}`);
    }
    return { agreed: false, reason: `block ${n}: ${h.reason}` };
  }

  async function callRef(method, params) {
    const n = num(params[1]);
    return agreementRef(method, await all(method, params), n, null);
  }

  async function agreementRef(method, answers, n, why) {
    const h = await agreedHeader(n);
    const ok = answers.filter((a) => !a.error);
    const shas = new Set(ok.map((a) => sha(method, a.result)));
    const base = { answers: summarize(answers), ...(why ? { note: why } : {}) };
    if (!h.header) return { agreed: false, reason: `block ${n}: ${h.reason}`, ...base };
    if (ok.length < 2 || shas.size !== 1) return { agreed: false, reason: `${ok.length} of ${answers.length} upstreams answered with ${shas.size} distinct answers`, ...base };
    if (method === "eth_getTransactionReceipt" && ok[0].result.blockHash.toLowerCase() !== h.header.hash.toLowerCase()) return { agreed: false, reason: "receipt names another block", ...base };
    return { agreed: true, tier: "agreement", finality: await finalityOf(n), sha: [...shas][0], ...base };
  }

  async function logsRef(filter) {
    const from = num(filter.fromBlock), to = num(filter.toBlock);
    const linked = await linkedHeaders(from, to);
    const split = await splitCheck(filter, from, to);
    if (!linked.headers) return { agreed: false, reason: linked.reason, split, conflicts: splitConflicts(split, null, false) };
    const truth = [];
    const missing = [];
    for (const header of linked.headers) {
      if (!bloomAdmits(header.logsBloom, filter)) continue;
      const r = await receiptsOf(header);
      if (!r.receipts) { missing.push(`${num(header.number)}: ${r.reason}`); continue; }
      truth.push(...logsMatching(r.receipts, filter));
    }
    const finality = await finalityOf(to);
    const conflicts = splitConflicts(split, sha("eth_getLogs", truth), missing.length === 0);
    if (!missing.length) return { agreed: true, tier: "receipts", finality, sha: sha("eth_getLogs", truth), logs: truth.length, split, conflicts };
    // Without receipts for every admitted block: agreement, consistent splits, and every log in an
    // admitting block of the verified chain.
    const byNumber = new Map(linked.headers.map((hd) => [num(hd.number), hd]));
    const wholes = split.upstreams.filter((u) => u.whole);
    const shas = new Set(wholes.map((u) => u.sha));
    const placed = wholes.every((u) => u.whole.every((l) => {
      const hd = byNumber.get(num(l.blockNumber));
      return hd && hd.hash.toLowerCase() === l.blockHash.toLowerCase() && bloomAdmits(hd.logsBloom, { address: l.address, topics: [l.topics[0]] });
    }));
    const ok = wholes.length >= 2 && shas.size === 1 && wholes.every((u) => u.consistent) && placed;
    if (!ok) return { agreed: false, reason: `receipts unavailable (${missing.join("; ")}) and the fallback checks did not pass`, split, conflicts };
    return { agreed: true, tier: "agreement", finality, sha: [...shas][0], note: `receipts unavailable: ${missing.join("; ")}`, split, conflicts };
  }

  // Upstreams whose split halves do not add up to their whole range, or, when receipts decided the
  // truth, whose whole range differs from it.
  function splitConflicts(split, truthSha, receiptsDecided) {
    const out = [];
    for (const u of split.upstreams) {
      if (u.error) out.push({ slug: u.slug, kind: "error", detail: u.error });
      else if (!u.consistent) out.push({ slug: u.slug, kind: "halves-differ-from-whole", whole: u.count, halves: u.splitCount });
      else if (receiptsDecided && u.sha !== truthSha) out.push({ slug: u.slug, kind: "whole-differs-from-receipts", whole: u.count });
    }
    return out;
  }

  // Each upstream's whole range, and its two halves, which must add up to the whole.
  async function splitCheck(filter, from, to) {
    const mid = from + Math.floor((to - from) / 2);
    const upstreamsOut = [];
    for (const u of upstreams) {
      const whole = await ask(u, "eth_getLogs", [filter]);
      const lo = await ask(u, "eth_getLogs", [{ ...filter, fromBlock: hex(from), toBlock: hex(mid) }]);
      const hi = to > mid ? await ask(u, "eth_getLogs", [{ ...filter, fromBlock: hex(mid + 1), toBlock: hex(to) }]) : { result: [] };
      if (whole.error || lo.error || hi.error) { upstreamsOut.push({ slug: u, consistent: false, error: whole.error ?? lo.error ?? hi.error }); continue; }
      const halves = [...lo.result, ...hi.result];
      upstreamsOut.push({ slug: u, whole: whole.result, sha: sha("eth_getLogs", whole.result), count: whole.result.length, splitCount: halves.length, consistent: sha("eth_getLogs", halves) === sha("eth_getLogs", whole.result) });
    }
    return { upstreams: upstreamsOut };
  }

  // The reference for one request; `reference.anchor()` gives the round's finality anchor.
  const reference = async (method, params) => {
    if (method === "eth_getBlockByNumber") return blockRef(num(params[0]));
    if (method === "eth_getTransactionReceipt") return receiptRef(params[0]);
    if (method === "eth_getBalance" || method === "eth_getStorageAt") return stateRef(method, params);
    if (method === "eth_call") return callRef(method, params);
    if (method === "eth_getLogs") {
      const ref = await logsRef(params[0]);
      if (ref.split) ref.split = { upstreams: ref.split.upstreams.map(({ whole, ...u }) => u) };
      return ref;
    }
    return { agreed: false, reason: `no reference method for ${method}` };
  };
  reference.anchor = anchor;
  return reference;
}

function summarize(answers) {
  return answers.map((a) => (a.error ? { slug: a.slug, error: a.error, archiveRefusal: a.archiveRefusal } : { slug: a.slug, sha: a.result === undefined ? null : crypto.createHash("sha256").update(JSON.stringify(a.result)).digest("hex").slice(0, 16) }));
}
