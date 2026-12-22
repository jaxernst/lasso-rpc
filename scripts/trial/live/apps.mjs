// Three Ethereum mainnet app workloads, each modelled on open-source app code named in `source`.
// An action is what the app does for one screen: stages run one after another and the requests in
// a stage run concurrently. Every request is pinned to the round's block so answers can be checked
// by cross-upstream agreement.
import { keccak256 } from "../tx.mjs";

const selector = (signature) => keccak256(Buffer.from(signature)).subarray(0, 4).toString("hex");
const word = (hex) => hex.replace(/^0x/, "").toLowerCase().padStart(64, "0");
const uint = (n) => word(BigInt(n).toString(16));
const bytesWord = (hex) => {
  const body = hex.replace(/^0x/, "");
  return uint(body.length / 2) + body.padEnd(Math.ceil(body.length / 64) * 64, "0");
};
export const encode = (signature, ...words) => "0x" + selector(signature) + words.join("");

// Multicall3.aggregate3((address target, bool allowFailure, bytes callData)[])
export function aggregate3(calls) {
  const tuples = calls.map(({ target, callData }) => word(target) + uint(1) + uint(0x60) + bytesWord(callData));
  let offset = 32 * tuples.length;
  const heads = tuples.map((t) => { const h = uint(offset); offset += t.length / 2; return h; });
  return encode("aggregate3((address,bool,bytes)[])", uint(0x20), uint(calls.length), ...heads, ...tuples);
}

const MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11";
const T = {
  USDC: "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48",
  USDT: "0xdac17f958d2ee523a2206206994597c13d831ec7",
  DAI: "0x6b175474e89094c44da98b954eedeac495271d0f",
  WETH: "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2",
  WBTC: "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599",
  LINK: "0x514910771af9ca656af840dff83e8264ecf986ca",
  UNI: "0x1f9840a85d5af5bf1d1762f925bdaddc4201f984",
  STETH: "0xae7ab96520de3a18e5e111b5eaab095312d7fe84",
};
// Well-known public addresses: a person's published address and exchange hot wallets.
const HOLDERS = [
  "0xd8da6bf26964af9d7eed9e03e53415d37aa96045",
  "0x28c6c06298d514db089934071355e5743bf21d60",
  "0x267be1c1d684f78cb4f6a176c4911b741e4ffdc0",
  "0x40b38765696e3d5d8d9d834d8aad4bb6e418e489",
];
const QUOTER_V1 = "0xb27308f9f90d607463bb33ea1bebb41c27ce5ab6";
const POOLS = [
  { pool: "0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640", tokenIn: T.WETH, tokenOut: T.USDC, fee: 500, amountIn: 10n ** 18n },
  { pool: "0x8ad599c3a0ff1de082011efddc58f1908eb6e6d8", tokenIn: T.USDC, tokenOut: T.WETH, fee: 3000, amountIn: 5000n * 10n ** 6n },
  { pool: "0xcbcdf9626bc03e24f779434178a73a0b4bad62ed", tokenIn: T.WBTC, tokenOut: T.WETH, fee: 3000, amountIn: 10n ** 7n },
  { pool: "0x11b815efb8f581194ae79006d24e0d814b7697f6", tokenIn: T.WETH, tokenOut: T.USDT, fee: 500, amountIn: 2n * 10n ** 18n },
];
const AAVE_UI_POOL_DATA_PROVIDER = "0x2dad8162a989cd99d673de4425bb2298db1e1aa2";
const AAVE_POOL_ADDRESSES_PROVIDER = "0x2f39d218133afab8f2b819b1066c7e434ad94e9e";

const call = (to, data) => ({ method: "eth_call", params: (block) => [{ to, data }, block] });
const balance = (address) => ({ method: "eth_getBalance", params: (block) => [address, block] });

export const APPS = [
  {
    id: "wallet-portfolio",
    label: "Wallet portfolio: native balance plus ERC-20 balances through Multicall3",
    source: "https://github.com/MetaMask/core/blob/main/packages/assets-controllers/src/multicall.ts",
    deadlineMs: 2000,
    actions: HOLDERS.map((holder) => [[
      balance(holder),
      call(MULTICALL3, aggregate3(Object.values(T).map((token) => ({ target: token, callData: encode("balanceOf(address)", word(holder)) })))),
    ]]),
  },
  {
    id: "dex-quote",
    label: "DEX quote: Uniswap v3 pool constants, then a Quoter quoteExactInputSingle",
    source: "https://github.com/Uniswap/examples/blob/main/v3-sdk/quoting/src/libs/quote.ts",
    deadlineMs: 1500,
    actions: POOLS.map(({ pool, tokenIn, tokenOut, fee, amountIn }) => [
      [call(pool, encode("token0()")), call(pool, encode("token1()")), call(pool, encode("fee()"))],
      [call(QUOTER_V1, encode("quoteExactInputSingle(address,address,uint24,uint256,uint160)", word(tokenIn), word(tokenOut), uint(fee), uint(amountIn), uint(0)))],
    ]),
  },
  {
    id: "lending-market",
    label: "Lending market: Aave v3 reserves and a user's positions through UiPoolDataProviderV3",
    source: "https://github.com/aave/aave-utilities/blob/master/packages/contract-helpers/src/v3-UiPoolDataProvider-contract/index.ts",
    deadlineMs: 2500,
    actions: HOLDERS.map((user) => [[
      call(AAVE_UI_POOL_DATA_PROVIDER, encode("getReservesData(address)", word(AAVE_POOL_ADDRESSES_PROVIDER))),
      call(AAVE_UI_POOL_DATA_PROVIDER, encode("getUserReservesData(address,address)", word(AAVE_POOL_ADDRESSES_PROVIDER), word(user))),
    ]]),
  },
];

// The JSON-RPC requests of one action at a block, stage by stage.
// `ctx` carries round data a request may need beyond the block; a request with `when` is left out
// of rounds where it returns false, and a stage left empty is dropped.
export const materialize = (stages, block, ctx = {}) => stages
  .map((stage) => stage.filter((r) => !r.when || r.when(ctx)).map((r) => ({ method: r.method, params: r.params(block, ctx) })))
  .filter((stage) => stage.length);

// The key that matches a request seen at an upstream to the workload request it serves, whatever
// JSON-RPC id or field order a proxy used.
export function requestKey(method, params) {
  if (method === "eth_call") {
    const [tx, block] = params ?? [];
    return `${method}|${String(tx?.to).toLowerCase()}|${String(tx?.data ?? tx?.input).toLowerCase()}|${normBlock(block)}`;
  }
  if (method === "eth_getBalance") return `${method}|${String(params?.[0]).toLowerCase()}|${normBlock(params?.[1])}`;
  if (method === "eth_getStorageAt") return `${method}|${String(params?.[0]).toLowerCase()}|${normBlock(params?.[1])}|${normBlock(params?.[2])}`;
  if (method === "eth_getBlockByNumber") return `${method}|${normBlock(params?.[0])}|${Boolean(params?.[1])}`;
  if (method === "eth_getTransactionReceipt") return `${method}|${String(params?.[0]).toLowerCase()}`;
  if (method === "eth_getLogs") {
    const f = params?.[0] ?? {};
    const topics = (f.topics ?? []).map((t) => (t === null ? null : [t].flat().map((x) => x.toLowerCase())));
    return `${method}|${JSON.stringify([[f.address ?? []].flat().map((a) => a.toLowerCase()), topics, normBlock(f.fromBlock), normBlock(f.toBlock)])}`;
  }
  return null;
}
const normBlock = (b) => (typeof b === "string" && /^0x[0-9a-f]+$/i.test(b) ? "0x" + BigInt(b).toString(16) : typeof b === "object" && b ? JSON.stringify(b) : String(b));
