# Changelog

All notable changes to Lasso RPC will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **One-line provider setup.** `LASSO_PROVIDERS="alchemy://KEY,drpc://KEY"` makes the public profile, and so the default routes, serve only those accounts, on every chain each provider serves; `public` in the list adds the shipped free providers. A profile file takes the same line as a top-level `providers` list, where an entry can be a mapping with `only` to choose its chains. Order sets priority, chain settings come from the shipped public profile, and a chain or provider the profile writes itself wins, including chain settings under their older names. Alchemy, Infura, Ankr, dRPC, Tenderly, BlockPI, Dwellir, thirdweb and Chainstack are supported, on the chains and WebSocket addresses shown in each provider's docs or listed there under an address pattern they document. A key Lasso couldn't hide in replies and logs, such as one made only of letters, one that reads as `0x` hex data or one that is hex of fewer than four distinct digits, is refused at load. `lasso check-config --expand` prints the result with endpoints cut to their host and keys redacted. Errors name the entry's position and never its text. With `LASSO_PROVIDERS` set, a warning at load and in `check-config` names, by id, the providers the public profile file lists that the line leaves out and the shipped profile doesn't have. Without the variable or a `providers` list, profiles load exactly as before. See [One-line provider setup](docs/CONFIGURATION.md#one-line-provider-setup).
- **A provider line reaches 70 more chains:** Polygon, Avalanche C-Chain, Linea, Monad, Mantle, Plasma, Sonic, Berachain, Etherlink, MegaETH, Arc, Plume and Pharos, the BNB Smart Chain, Polygon Amoy and Avalanche Fuji testnets, and the other mainnets and testnets on Alchemy's list that answer on their own public address and average under 24 seconds a block, on the providers whose docs show them. Lasso ships no free providers for them, so they appear only on a profile whose line names a provider that serves them, and `public` stays on its 12 chains. Their chain ids and block times are kept in `config/line_chains.yml`, each with the chain's own docs page, explorer or block timestamps it was read from. A profile that writes one of these chains itself keeps its own settings and providers. See [One-line provider setup](docs/CONFIGURATION.md#one-line-provider-setup).
- **Chains set up by a provider line sleep until a client needs them.** Asleep, a chain gets no block checks, chain identity checks or `newHeads`, and holds no WebSocket connection unless an awake chain shares the upstream; readiness stays ready and the dashboard shows it as asleep. A configuration reload retries a WebSocket closed for a rejected key, waiting for the next wake if the chain is asleep. The first client request or subscription wakes it at once, and it sleeps again 30 minutes after the last request ended with no subscription open. Heights from before a sleep are forgotten; rests and used-up allowances are kept. `[:lasso, :chain, :woke]` and `[:lasso, :chain, :slept]` telemetry mark each change. Chains written in a profile with their own providers never sleep. See [Sleeping chains](docs/CONFIGURATION.md#sleeping-chains).
- `LASSO_BIND_ADDRESS` sets the IPv4 or IPv6 address a release's HTTP listener binds, such as `127.0.0.1` for a node only its own machine calls, without editing the release's `runtime.exs`. Unset or empty, it still listens on every IPv4 address, `0.0.0.0`. A value that is not an address fails startup. See [Environment Variables Reference](docs/DEPLOYMENT.md#core).
- `lasso_stream_deliveries_total` counts the subscription events handed to a client connection, by profile, chain and kind. A few may be dropped after that, such as one for a subscription that just ended.
- **Method allow lists and patterns.** `capabilities.supported_methods` names the only methods a provider gets. There and in `unsupported_methods`, a name ending in `*` covers every method with that start, such as `eth_getBlock*` or `debug_*`. A method no provider may serve is refused with `-32601` and no upstream call, so the same list on every provider limits the whole endpoint. The one exception is `eth_sendRawTransaction` when no route applies to it: it isn't sent, but Lasso may look up its hash on a provider that allows `eth_getTransactionByHash`, and returns the hash if the transaction is already known. Lasso's own `newHeads` subscription and head polls follow these declarations too: a provider that may not serve `eth_subscribe` is polled over HTTP instead, if it may serve `eth_blockNumber`. Some of Lasso's own calls don't follow the list; the documentation names them. A configuration with no `supported_methods` changes in these ways. `unsupported_categories: [subscriptions]` and `unsupported_methods: [eth_subscribe]` now also stop Lasso's background `newHeads` on that provider; before, they stopped only client subscriptions. `unsupported_methods: [eth_blockNumber]` and `unsupported_categories: [core]` now also stop HTTP head polls to that provider; without a `newHeads` subscription, Lasso then has no background heads from it. An empty string in `unsupported_methods` now fails the load or reload; before, it was ignored. An existing `unsupported_methods` entry with a `*` matched nothing before: at the end of a name it now matches, and anywhere else it fails the load. Under a [route](docs/ROUTING.md#routes), a request pinned to a provider the route allows but whose declarations refuse the method now gets `-32601` with `data.reason: "unsupported_method"`; it used to get `-32602`, `not found`. This changes the answer for existing profiles that use `unsupported_methods` or `unsupported_categories` with a route, so update a client that matches on `-32602` there. A pin that allows failover still gets `-32602`. A read or a send also gets `-32601` when declarations refuse it at every provider its route can use: the listed ones on an `only` route, and the listed ones and the general pool on a `prefer` route. It used to get `-32000`, marked retryable for a send. See [Provider Capabilities](docs/CONFIGURATION.md#provider-capabilities).
- **An event for each HTTP identity probe sent.** `[:lasso, :provider, :health_probe, :stop]` reports each `eth_chainId` probe sent to an upstream over HTTP, with its duration, outcome and a bounded error category; a probe that was skipped, refused locally or never connected emits nothing. It and `[:lasso, :block_sync, :poll, :completed]` now carry `profiles`, every profile that references the upstream, so a handler can leave out the ones it doesn't report. See [Observability](docs/OBSERVABILITY.md).
- **Log verification.** A chain in a profile can set `verify_logs: full`. Lasso then checks each `eth_getLogs` answer for one block hash, or a range of one or two numbered blocks, against that block's header and receipts before returning it. For a block named by hash, an answer with no logs can be verified with one provider, and an answer with logs needs matching evidence credited to a different inferred operator. For a numbered range, each height needs matching evidence credited to a different inferred operator, and the answering provider must name that same hash in its rows or its own header. A confirming header from another operator does not upgrade a match on the answering operator's own evidence. A header bloom that rules out the filter can establish an empty result without a receipts read. On a chain with one provider, or pinned to one without failover, a request by number is always unverified, and so is an answer with logs to a request by hash, unless the block was cached from another operator. Operators are inferred from each provider's hosts in one normal form, so a port alone never makes a second operator. It is off by default and in every bundled profile. See [Log verification](docs/LOG_VERIFICATION.md).
  - **Evidence** comes from another upstream the profile routes `eth_getBlockByNumber`, `eth_getBlockByHash` and `eth_getBlockReceipts` to, even one it never asks for logs, and from the answering upstream only when no other can serve. It is never read from a provider with a `request_budget`. An upstream whose reads fail, don't verify or come back late is asked last for ten seconds. A request pinned to a provider, or excluding providers, reads evidence only within that scope, and a pinned one only where the profile's routes allow. When they allow none, no evidence request is sent: a search by block hash can still be verified against a block Lasso already holds, and any other answer is served unverified. After a route reload, a read already under way finishes on the old routes, within about 4 s. Requests share a fetch only when they have the same provider pin, failover setting, upstream transport and exclusions.
  - **A wrong answer**, one shown to leave out, change, add or reorder logs, is refused, and Lasso tries another upstream. If every answer is refused, the client gets the retryable `-32000 Upstream logs contradict block evidence`.
  - **No header proves logs wrong; only receipts do.** Rows naming another block than the evidence's are judged by that block's receipts, read by hash within the same 500 ms, and are refused only when those receipts refute the rows; a null, a failed read or a header for another block leaves them unproven. In a range of two blocks, each block is judged on its own, so while the other block's evidence is missing, rows contradicting a block's receipts are refused, rows naming another block there open a dispute, and an answer with a row Lasso can't read there is held. A log isn't called missing while a row whose block number can't be read may be it, unless the other rows there are wrong by themselves.
  - **A first answer with no rows at a numbered block whose receipts hold a matching log is an error.** It may have left out the whole block, or be right beside logs of a replaced block, and no header can tell the two apart. The client gets the retryable `-32000 Upstreams disagree about this block, retry`, and Lasso doesn't get the logs from another upstream, so a retry that reaches the same upstream can fail again. The same error ends a request whose held answer has no rows at a height where the next upstream returns logs of another block. While an answer is held or a `null` is being recovered, a later answer that leaves a block out is only refused. A request by `blockHash` still replaces such an answer, as does one whose rows show which block they left a log out of.
  - **A match on evidence from the answering upstream's own operator** is served but never verified, except an answer with no logs for a block named by hash. A provider whose operator Lasso can't identify never leads to `verified`, whether it gives the answer or the evidence, with the same exception. A cached block keeps the credit of the provider it first came from, so the same search by hash can read `verified` or not, depending on which provider answers. For a numbered block, Lasso still reads one header from another operator when one answers in time, and a different block there means the upstreams disagree. A match on another operator's evidence also needs the answering upstream's own header to name the block at each height its answer has no row in; without it the match is served unverified.
  - **When upstreams name different blocks at one height,** an answer that the receipts of the block it names don't contradict, including when those receipts can't be read, is served unverified once another operator backs that block, by its header at that height or by an alternate that names it, through its rows or, where neither answer has any, its own header, and that those receipts don't contradict. Until then no alternate naming another block replaces it, however many upstreams name that block, and with no backing the client gets the retryable `-32000 Upstreams disagree about this block, retry`.
  - **`transactionHash` is compared with the header's list of transactions,** since a block hash doesn't prove the hashes named in receipts. The list comes from the provider that named the block, also when the block's receipts were cached from another. An answer with rows that otherwise matches is unverified when that list is missing, malformed or not as long as the receipts, and doesn't replace a held answer unless it settles a dispute by backing that answer's block. Known limit: two operators returning the same wrong hashes can replace a right answer. That answer is served unverified (`sources_disagree`).
  - **Some answers are held while other upstreams are tried, then served unverified:** answers whose transaction hashes differ from the list in the block's header read, that have a row Lasso can't read (including a key spelled in another case, or repeated: a repeated key is judged on its last value, so a wrong value is refused), or that have a row past the block's last receipt.
  - **Cost.** The check waits at most 500 ms, or less when the client's timeout leaves less. Missing evidence alone leaves an answer unverified. Once upstreams have named different blocks, a check that can't finish can end in the retryable dispute error above. A node makes at most 32 evidence fetches at once, counting each header read made for one answer. For a numbered block it reads one header, one more to cross-check an answer or to ask the answering upstream which block it holds, and the receipts when the block isn't cached and may hold matching logs. When upstreams name different blocks, it reads the block the answer names by hash, one header from another operator and other upstreams' answers. In the measured dispute cases, Lasso made 4 to 6 evidence calls and 2 to 3 `eth_getLogs` calls, compared with 2 evidence calls and 1 `eth_getLogs` call in the baseline. The request spends at most 500 ms waiting for evidence. Alternate logs calls use the request's remaining send budget and deadline. These reads count against your provider plans.
  - A log with fewer topics than the filter has positions, short only of trailing nulls, may be returned or left out, since clients differ on it.
  - Setting `:lasso, :log_evidence` to `false` stops the check on every profile. It never turns the check on.
- **A client can shorten a request's timeout.** Send `?timeout_ms=800` or `X-Lasso-Timeout-Ms: 800`, or put `timeout_ms` in a WebSocket URL to cover the requests on that connection, except `eth_subscribe` and `eth_unsubscribe`. It can't extend a method's own timeout, and without it every deadline stays as it was. A provider that runs out of time under a client timeout below the method's isn't ranked lower for it, its circuit doesn't change, and `try_hung_providers_last` doesn't count it as a hang. Batches change even when no client sends a timeout: an item that the batch's 8-second limit leaves less than 90% of its method's timeout no longer counts against the provider when it times out. With at least 90%, it still counts. See [Client timeout](docs/API_REFERENCE.md#client-timeout).
- **Log verification after the answer.** `verify_logs: after` sends each `eth_getLogs` answer marked unverified, without waiting for the check, and checks it afterwards against its block's header and receipts. It covers one block, or a range of one or two. A wrong answer is still served and no route changes; the check tells the operator, in `lasso_log_checks_total` and one log line for an answer that receipts prove wrong. `verify_logs_sample: N` checks one answer in N. A node runs at most 8 of these checks. An answer that finds no place, or whose reply is over 2 MB, isn't checked, and `lasso_log_checks_dropped_total` counts it. Requests pinned to a provider aren't checked. See [Answer first, check afterwards](docs/LOG_VERIFICATION.md#answer-first-check-afterwards).
- **A cheap check for a left-out newest block.** With `verify_logs: light`, an `eth_getLogs` answer of any width with no logs at its newest two heights is compared with the block headers Lasso already holds from `newHeads`. If a header's bloom leaves room for a match, Lasso asks one provider of another operator, once, for at most 500 ms, and serves that answer only when it has every log of the first, the same in every field, and the held headers support each log it adds. It never fetches a header, never returns an error of its own and verifies nothing: `log_check` says what the headers showed in `bloom_check`, `bloom_reason` and `bloom_blocks`, and `[:lasso, :rpc, :log_gap]` counts it. It misses a block with only some logs left out, a height with no header held, and blocks whose bloom is too full. A second provider that invents a log the bloom allows is believed, and a second answer can also hold logs from a block that has since been replaced. See [The light level](docs/LOG_VERIFICATION.md#the-light-level).
- **Try a provider last for a method it hangs on.** With `try_hung_providers_last: true`, a profile's reads routed by priority stop asking a provider first for a method it leaves unanswered. When two reads of a method in a row time out on a route (a provider over HTTP or WebSocket) and another route returns results for them, the route that timed out comes after the others for that method for 10 seconds. Then one read tries it first again: any answer restores its place, and another hang holds it for 10 more seconds. Without it, every such read waits out the first provider's share of the timeout for as long as the hang lasts. It is off by default. While a route is held back, the reads go to the next one, which may be slower, cost more or be a block behind. See [Providers that hang on a method](docs/CONFIGURATION.md#providers-that-hang-on-a-method).
- **A default strategy per profile or chain.** `strategy: priority` on a profile, or on one chain, makes the plain URL follow your `priority` order, so clients no longer need `/rpc/priority/:chain`. It takes any strategy the URLs accept. The chain's value wins over the profile's, and a strategy in the URL wins over both. With neither set, plain URLs keep the node's default. See [Setting the default strategy](docs/CONFIGURATION.md#setting-the-default-strategy).

### Changed

- Under `verify_logs: full`, client metadata's `log_check` reports `completeness` and `log_contents` as `verified` when the served answer matched verified block evidence, with `evidence_basis` (`independent` when that evidence is credited to upstreams of other operators, which named the block, or `same_source` when any of it is credited to the answering upstream's operator or to one Lasso can't identify, which is verified only for an answer with no logs for a block the request named by hash) and `checked_blocks`, and adds `verify_logs: "full"`, so a request the check ran for can be told apart. A served match can still be unverified. `canonicality` stays `unverified`. At `off`, `log_check` is unchanged.
- **A plan's small `eth_getLogs` range is range advice too.** When every provider refuses with a text such as `you can make eth_getLogs requests with up to a 10 block range`, the client gets the `-32005` range error with `data.max_block_range` 9 instead of the provider's own `-32600`, message and data, so a client that matches those needs the new ones. A plan refusal of the method itself keeps the provider's own error, and so does one of a one-block read under `-32600`. **A one-block plan refusal under another code changes:** `Free tier max block range is 10` under `-32000`, `Maximum block range on the free plan is 100 blocks` under `-32602`, or `ranges over 100 blocks are not supported on free plan` under `35`, now gives the provider's code, message and data once every provider tried has refused, where it gave `-32006` and said history may not be retained. `eth_getLogs is limited to a 5 range` under `-32600` now tries the remaining providers instead of ending the read, and gives 4, the lower reading of a number that does not say how it counts. `limited to a 5 block range` tries them too, but gives no cap and keeps the provider's own error. `ranges over 100 blocks are not supported on free plan` gives 100, where it gave `null`. `getLogs request exceeded max allowed range` is a range refusal with no cap. A suggested range wider than the stated cap is left out of the message. Filling the logs a subscription missed is unchanged: the texts newly read as range refusals don't make Lasso split a fill.
- Removed `ethereum_merkle`, `ethereum_onfinality` and `arb_sepolia_onfinality` from the shipped Public profile. Requests pinned to these IDs through `/rpc/provider/<id>/<chain>` no longer work on that profile.
- By default, `ethereum_bloxroute` no longer receives `eth_getLogs`.
- By default, `arbitrum_drpc` and `arbitrum_publicnode` receive state reads up to 64 blocks back (previously 6,000). Older reads use other eligible providers. The Chainstack example's Arbitrum dRPC fallback uses the same revised limit.

### Fixed

- **A provider that goes silent on both its HTTP and WebSocket addresses now leaves first place on both.** Under `priority`, its HTTP circuit opened but its WebSocket circuit never did, so reads kept going to the silent socket first for as long as the hang lasted. A read that times out over a WebSocket now asks for an `eth_chainId` probe over that socket, and the circuit opens if the provider replies to nothing on it for 5 seconds. The socket is then probed until it answers, and that answer closes the circuit. An answer to a probe sent before the circuit's last change closes nothing, so recovery can take one more probe. A provider that answers strictly in order also loses its circuit when one slow read holds its socket for those 5 seconds; if it is the only provider, reads are refused for the cooldown, about a second. A socket that answers `eth_chainId` but holds reads keeps its circuit closed, as on HTTP.
- **A hung provider's HTTP circuit opens one probe sooner.** It opens when a read and a probe both time out, about 5 seconds after the first timeout under steady traffic, instead of after two such probes. A provider whose `eth_chainId` takes over 5 seconds right after a read timed out now has its circuit opened by that one probe.
- A WebSocket that a provider closed for a rejected key is no longer dialled again when Lasso retries a reload's unfinished cleanup or restarts its own workers. It gets one new try when the configuration is next reloaded, as intended.
- Configured provider credentials echoed in hex data in execution reverts are masked with `*` while keeping the revert decodable.
- A WebSocket URL with both a profile and a strategy now uses that strategy. `/ws/rpc/profile/:profile/fastest/:chain`, and the same path with `load-balanced`, `round-robin`, `balanced-fast` or `latency-weighted`, used the node's default instead; only `priority` was read. This applies whether or not the profile sets `strategy`. A `?strategy=` in the URL still wins over the path.
- A read that was sent and passed its deadline while the configuration was republished now gets the answer it would get with no provider left to try, usually `-32007 Request timeout`. It used to get `-32000 Request deadline exhausted`. A log read still gets an earlier provider's block range advice first.
- A read no longer stops at 60% of its deadline to save time for providers that can't take it. A provider that declares it doesn't serve the method, through `supported_methods`, `unsupported_methods` or `unsupported_categories`, or whose `max_block_range` is too small for an `eth_getLogs`, used to count as one to try next under `priority` and `load_balanced`. When that ruled out every other provider, the only one that could answer lost 40% of the time. It now gets all of it. For `max_block_range` this also applies under `fastest` and `balanced_fast`. If that one provider hangs, the client now waits the whole deadline for the error instead of 60% of it.
- `BenchmarkStore.get_recent_calls/3` keeps its 30-second window and newest-first order when the system clock steps. It also reads only the newest rows, where it used to scan a chain's whole table, up to 86,400 rows, in the process that records every call.
- A successful configuration reload now ends the background retry left by an earlier failed one. The retry used to read the whole configuration again up to about 30 seconds later, and one already running could put back the older configuration it had read.
- A head check that Lasso refuses before sending, because the provider's circuit is open, its chain identity is refused or Lasso's own limit on open requests is reached, no longer counts as a failed check. Before, two such checks in a row marked the provider's HTTP health degraded and five marked it unhealthy, though it was never asked. A failed connection or TLS handshake, an error reply that counts against health, such as a server error, and a check that ran out of time still count, now also when `:custom_origin_resolver` had refused its connection. When a provider's HTTP head checks stop, for example after a reload declares `eth_blockNumber` unsupported or sets `background_observations: false`, the health they reported is cleared. Before, a provider they had marked unhealthy stayed so.
- A profile reload that repoints a provider ID while a head check for the old upstream is starting no longer credits that upstream with the new one's answer. When another profile kept the old upstream in use, the new one's height could become its head and mark it healthy, or the new one's error could count as its failed check. Such a check now changes nothing.
- A request to an HTTP upstream no longer picks a pooled connection that has been idle for more than 2 seconds. Lasso closes it and uses another, opening a new one if none is fresh. Many servers close an idle connection after about 5 seconds, and a request sent as that close arrived failed with `Connection closed`. Head polls are exposed to this: by default they run every two block times and at least 5 seconds apart, or every 12 seconds when the block time is unknown. An upstream whose connections all sit idle for more than 2 seconds between requests now costs a new TCP connection each time, and over HTTPS a TLS handshake too.
- A request whose profile is removed after a provider failed, and before the next one is asked, now releases that error's response bytes when it is refused, and counts the failed attempt's upstream time. The bytes used to stay charged until the process that made the request ended. The failure now also reaches credential health when the provider rejected its key, and the `[:lasso, :rpc, :upstream_capacity]` count when it answered `429` or its quota was used up. This path used to miss both.
- When many answers for a chain arrived at once and one could not be added to the provider statistics, Lasso stopped using those statistics for the whole profile and chain. Until 32 more successful attempts were recorded, `fastest` and `balanced-fast` chose between providers without them, so reads could go to a slower one. Lasso now leaves out only that one sample.
- When two heads arrive almost together on one WebSocket feed, rounding no longer drops the newer one. It could be dated 1 ms before the other and be refused, and the provider then counted as one block lower until its next head.
- `lasso_subscription_events_total` names the profile of a subscription event dropped because it came from a provider the subscription had left, or while the subscription was degraded. The `profile` label used to read `unknown`. The event behind it, `[:lasso, :stream, :dropped_event]`, now carries `profile`.

## [0.17.0] - 2027-01-01

### Added

- **Compressed RPC answers over HTTP.** `LASSO_HTTP_COMPRESSION=true` gzips HTTP RPC answers over 300 bytes for clients that send `Accept-Encoding: gzip`, so large answers such as logs use less bandwidth and more CPU. WebSocket frames are unchanged. Off by default. See [Compressed answers](docs/CONFIGURATION.md#compressed-answers).
- **Browser access rules.** `LASSO_CORS_ORIGINS` names the sites whose pages may read Lasso's HTTP answers, such as `https://app.example.com` or `https://*.example.com`. Other sites get no CORS headers. Unset, or set to `*`, every site is allowed as before. WebSockets are not affected. See [Browser origins](docs/CONFIGURATION.md#browser-origins).
- **Retry a `null` latest block.** A chain in a profile can set `retry_null_latest: true`. When `eth_getBlockByNumber`, `eth_getBlockReceipts` or `eth_getBlockTransactionCountByNumber` for `latest` answers `null`, Lasso then asks one other provider at the head, within the request's deadline and dispatch budget, and serves the original `null` if that one has no block either. It is off by default, and each such `null` can cost one more upstream request.
- A chain's `timeouts` in the profile set how long a method's requests may take on that chain, such as `eth_getLogs: 60000`, from 1 ms to 300 s, over HTTP and WebSocket. A quoted `"*"` sets every method without its own value, in place of the defaults. A reload applies them to new requests. Without either, a method keeps its default, and Lasso's own head polls and latency hedges keep the defaults too. An HTTP/1.1 connection now stays open for a request allowed more than 55 s, until its deadline plus 5 s, where it used to close after 60 s; other connections keep the 60 s limit. A load balancer with a 60 s idle limit still cuts longer requests. See [Timeouts](docs/CONFIGURATION.md#timeouts).

### Changed

- A JSON-RPC batch may hold 100 items by default, up from 50, so ethers v6's largest default batch is no longer refused whole. `LASSO_MAX_BATCH_REQUESTS` sets the limit at startup.
- A batch item's deadline now starts when the item starts running, not when the batch arrives, so waiting behind other calls no longer uses it up. No deadline is later than 8 seconds after the batch arrived, or than the method's own timeout from then if longer. An item still waiting then gets `-32005`, as before, with a message that it waited too long. One case gets worse: a call queued behind slow ones can start later than before, and can expire where it used to be sent. For example, an `eth_getLogs` queued behind hanging `eth_getBalance` calls used to go out within its own 5 seconds.
- An HTTP batch over the limit is refused with status 400, not 200, and an error that gives the limit and the client settings that split a batch. Before, ethers reported a missing response for each call.
- **An oversized `eth_getLogs` now says how far to narrow, in words range splitters read.** The message reads `Block range is too large: query exceeds max block range N for this profile's providers; reduce the eth_getLogs block range`, which Ponder and subsquid narrow on, or `query exceeds max results: ...` for a result-size limit. The code stays `-32005`. `data.max_block_range` is the widest cap a refusing provider stated, or the largest declared cap when Lasso refuses without a send, and `null` when no cap is known. After a send, it used to be the smallest cap declared among the refusing providers, and was absent when none was declared. See [log range exhaustion](docs/RPC_STANDARDS.md#log-range-exhaustion).
- **Five more `eth_getLogs` limit refusals are read as limits.** `query exceeds max results`, `maximum block range: N`, `query spans N blocks, but only M are allowed for this request`, `maximum allowed number of requested blocks is N` and `block range ... maximum allowed is N blocks` now count as capability refusals under any server error code. Before, `-32005` made them rate limits, which rest the provider, and `-32000` left them unclassified. The request still tries the remaining providers.
- **A refused provider rests for what its reply says.** A refusal for capacity with no stated wait rests the provider for 250 ms, doubling with each new rest up to 10 minutes, instead of 30 s. A stated wait, from a `Retry-After` header or the error body at any HTTP status, sets the shortest rest, up to 10 minutes; a zero in one place does not hide a wait stated in another. HTTP 402, or wording that says a day's, a month's or a plan's allowance or the credits are used up, rests it for an hour when no wait is stated, for client reads, signed sends, head checks and identity probes alike. A contract's revert of an `eth_sendRawTransaction` no longer counts as a capacity refusal, even when its message names a quota or a rate limit, so it rests no provider. Identity probes now classify a JSON-RPC error or 5xx body with the same rules as client reads. One answer to a client request, a head check or another of Lasso's own reads whose request started after the newest refusal arrived ends the rest and the doubling; a request that started before the refusal never ends it, even when its bytes leave afterwards. Every profile reads the same rest, and a breaker restart leaves it as it was. A resting provider still serves when no other route remains. For 10 s after an upstream refuses one of those, `balanced_fast`, the default route, spreads reads evenly over upstreams within four times the quickest mean of those not resting. There is no setting for these rests. Under steady traffic a provider that keeps refusing is asked again sooner than before: about seven times in the first 30 seconds instead of once while other providers can serve, then less and less often. A chain's only provider can be asked on every request. To stay under a limit you know, set the provider's `request_budget`. During the 10 seconds of even spreading, some reads go to providers up to four times slower than the quickest. The scoped `/api/ready` check can stay 503 longer on a chain with one provider; see [Liveness and readiness](docs/DEPLOYMENT.md#liveness-and-readiness). The rules are in [Rests](docs/RESTS.md).
- **A custom `:http_client` that returns the HTTP status returns one more element.** The success tuple is now `{:raw, bytes, lease, status, stated_wait_ms}`, where `status` may be `nil` and `stated_wait_ms` is the wait the reply's `Retry-After` header states, or `nil`. The two- and three-element forms still work. An adapter that returns the old four elements must add the fifth, or its attempts fail.
- **`upstream_capacity` telemetry for used-up wording.** A reply that Lasso reads as a day's, a month's or a plan's allowance or the credits being used up is now a rate limit, so it emits `[:lasso, :rpc, :upstream_capacity]`. For `Insufficient credits`, `daily request limit exceeded` and `You have reached the free tier monthly limit, please upgrade your plan`, the outcome is `:quota_exhausted`; for some other used-up wording, such as `Request limit for your plan exceeded`, it is `:throttled`. Before, under codes such as `-32000` and `-32603`, these examples were server or capability errors and emitted no capacity event. Codes `-32601`, `-32602`, `3`, `-32700` and `-32600` keep their class. Wording that Lasso reads as a limit on one request, such as `requested range exceeds the limit for your plan` or `Batch limit exceeded for your monthly plan`, is not used-up wording.
- **Two answers change for signed transactions sent by a method Lasso doesn't know.** What `eth_sendRawTransaction` returns is unchanged, except when a contract's revert names a quota or a rate limit: that is now handled like any other revert, so it counts toward the three sends and is followed by a lookup of the transaction. These changes are for a method Lasso recognizes as a send only by the signed bytes in it, which it still sends only once.
  - Refused with used-up wording that Lasso didn't recognize before, such as `Insufficient credits`, at HTTP 200 or 500 or over WebSocket, it now returns the provider's refusal instead of an indeterminate outcome. The refusal is the provider's word, not proof that the transaction was never broadcast.
  - Refused with used-up wording at HTTP 502, 503 or 504, it now always ends indeterminate. Before, wording Lasso recognized returned the refusal.
- **A subscription no provider can serve is refused at once.** When no provider the chain uses for `eth_subscribe` has a WebSocket URL, the client gets `-32000` with `data.reason: "no_websocket_provider"` instead of waiting about four seconds for a timeout. The refusal is permanent until the configuration changes, so retrying doesn't help. A WebSocket provider that is connecting, refused, resting or behind an open circuit doesn't cause it: those subscriptions still wait, and can be retried after a timeout. See [subscription errors](docs/API_REFERENCE.md#subscription-errors).

### Fixed

- `lasso stop` run without `RELEASE_COOKIE` now says first how to stop the node: press Ctrl-C twice in its terminal, or send it SIGTERM. The message used to open with Erlang distribution and leave SIGTERM to the end. It also no longer says that distribution is off, which it can't know, and it names all three settings a distributed node needs: `RELEASE_COOKIE`, `LASSO_NODE_ID` and `SECRET_KEY_BASE`. It still exits with status 1.
- Two consecutive probe timeouts no longer overwrite a change the HTTP circuit made at the same moment. A circuit that had just closed on a successful request could be reopened, and one that a failed request had just opened could have its recovery pushed back. The open is now dropped if the circuit has changed or restarted since the probe coordinator read it, and the next probe timeout reads it again.
- A provider whose HTTP circuit is half-open while its `newHeads` feed is live has its HTTP head checked at the normal interval, so it can return to use sooner. Before, the live feed kept its HTTP head checks at `http_backup_interval_ms`, three times the normal interval by default. With a healthy provider beside it, a half-open HTTP circuit rarely takes client reads, so a recovered provider usually waited for that slower check.
- A provider that closes a WebSocket with a reason like "Limit exceeded" now gets a new connection after the rate-limit wait. Before, Lasso took such a close as final and never connected to that provider again until it restarted. A close that names a wrong or missing key stays final.
- A WebSocket upgrade refused with HTTP 403 is tried again every 5 to 5.5 minutes. Before, Lasso stopped dialling until the next configuration change or restart, so a provider whose bot check or IP rule refused one connect stayed without a WebSocket after the refusal lifted. A 401 still waits for a configuration change.
- A WebSocket closed with 1003 or 1008 and a reason Lasso doesn't recognize, such as "Policy violation", is also tried again every 5 to 5.5 minutes instead of staying closed. A reason that names a refused credential still stops the redials.
- When `:custom_origin_resolver` refuses a WebSocket upstream's host, the connect now fails as a local refusal (`{:local_capacity_rejection, :dial_refused}`), as an HTTP dial through `Dial` already did. It used to fail as a network error, which counted against the upstream's WebSocket circuit, so a host the resolver refuses could open that circuit.
- A WebSocket frame that arrives in the same read as the upgrade response is no longer lost. Most often it is a close for a rejected key: the close was dropped, the TCP close after it looked like a dropped connection, and the socket dialled again with the same key. Those frames are now read as the connection's first, after it counts as connected.
- A circuit breaker process that restarts while a half-open attempt is in flight no longer refuses every other request on that circuit until the attempt ends. It used to take over the attempt's lease and then drop its result. Now it starts with the lease free. The old attempt still runs to its own deadline, so the provider can briefly see two attempts.
- A stall of over a second in the processes that end an HTTP request at its deadline can no longer return a connection that still owes a reply to the pool. The next request sent on that connection waited behind the old reply and could spend its whole time there. Finch's own timeout, one second after the deadline, put the connection back; now only Lasso's deadline ends a request, and it always drops the connection.
- A `null` inside a topic list of a `logs` subscription filter, such as `[null, "0xa..."]`, matches any topic in that position, as it does on nodes such as go-ethereum. Before, Lasso dropped the `null`, so the client silently missed logs. A list that also holds a malformed topic still goes to the upstream to be refused.
- A block tag such as `latest` in a `logs` subscription filter's `fromBlock` or `toBlock` reaches the provider as written. It used to be sent as `0xlatest`.
- The dashboard's caption for the `fastest` strategy says that timeouts count in the latency it ranks on. It used to say only successful requests count.
- Under a `sends` route, a private transaction or bundle that no provider could take because of a spent `request_budget` or another local limit now gets the documented error: `-32000` with `reason: "transaction_providers_unavailable"`, `retryable: true` and `upstream_attempts: 0`. A spent budget keeps its `retry_after_ms`. It used to return `-32005` with `reason: "upstream_request_budget_exhausted"`; `eth_sendRawTransaction` already returned the documented error.
- When no provider could take a private transaction, bundle or cancellation under a `sends` route, `next_action` now says it is safe to retry the same request. It used to say to resend the same signed transaction, which a cancellation doesn't contain.
- Lasso keeps the history limit it learned for a provider when that provider answers for a block newer than Lasso's reference head. One such answer used to hide the limit, so old state reads could go back to a provider that had pruned them.

## [0.16.2] - 2026-12-30

### Security

- Mint is updated to 1.12.2, which fixes [CVE-2026-155482](https://osv.dev/vulnerability/EEF-CVE-2026-155482) (medium). A provider in your config, if hostile or compromised, could send a response with an oversized `content-length` header that made Lasso spend extra CPU reading it. Requests from your own clients don't trigger it.

### Fixed

- Builds that download the Tailwind compiler work again. The `tailwind` installer 0.2.4 refused github.com's current certificate chain and stopped with `max_path_length_reached`; 0.5.3 accepts it. The compiler stays at 3.4.3. The installer now trusts the operating system's certificates, so if you build behind a custom certificate authority, add it there.
- A provider's API key or header value in your config can contain non-ASCII characters. Lasso accepted such a value, but Mint 1.12.1 refused to send the request.
- The dependency audit in CI fails when it finds an advisory. It used to print the advisory and pass.

## [0.16.1] - 2026-12-26

### Security

**Set `RELEASE_COOKIE` if you run the container image without one.** Until now, a container started without it opened Erlang's clustering ports, protected only by a secret that is the same in every copy of that image. So did a download started with `CLUSTER_DNS_QUERY` set and no cookie. Anyone who could reach those ports could run code in Lasso and read its provider keys.

- **Not affected:** Compose installs, which set their own cookie.
- **Who can reach the ports:** publishing only port 4000 keeps them closed outside the host, unless the container uses host networking. Other containers on the same network can reach them; in Kubernetes that's usually every pod in the cluster.
- **What changed:** Lasso opens those ports only when `RELEASE_COOKIE` is set, in the container and in the downloads. Without it, a node runs alone, and `lasso reload`, `rpc`, `remote`, `stop` and `pid` say that they need it. Check any health check or shutdown hook that calls them.
- **If your nodes form a cluster,** set the same private cookie on all of them before you upgrade (`openssl rand -hex 32`), or each one runs alone and the dashboard stops showing the others.
- **If you can't upgrade,** set the cookie and restart.
- **If someone you don't trust could reach those ports,** replace your provider keys.

### Fixed

- `newHeads` subscriptions work on Base with the default public profile, through `base_publicnode`. Before, they were refused with `Failed to create subscription`. `config/examples/chainstack.yml` sets the same.

## [0.16.0] - 2026-12-26

Not published on its own; its changes ship in 0.16.1.

### Added

- The shipped public profile adds `arbitrum_pocket`, for `eth_getLogs` ranges up to 3,000 blocks and logs back 100,000,000 blocks, about 10 months.
- `config :lasso, :block_publication, member: "..."` names the member a runtime joins block publication as, such as a region that outlives machine replacement. Without it, the runtime joins as its node ID, as before. An invalid value fails startup, and fence and remove commands take the member name, not the node ID. A runtime whose member is missing from a scope's roster logs that once per scope.
- `[:lasso, :block_sync, :poll, :completed]` is emitted once for each head poll dispatched to its planned route, for a host that keeps a history of each upstream's head. Its measurement is `duration_ms`; its metadata names the poll's `profile`, chain, `provider_id`, instance, transport and method, its `outcome`, the polled `height` on success, `observed_at_ms` and, for a failed poll, `error_category`. Polls refused before dispatch, cancelled, or not sent to the planned route emit nothing.
- Block publication commits, including scope creation, every `Operator` command and the runtime's quiescence fence, are announced to the other nodes, which reconcile on them instead of waiting for their next journal poll. A host that commits to the journal on its own can announce the commit with `Lasso.BlockPublication.Runtime.announce/2`; `Runtime.wake/0` returns the PubSub topic and message that wake reconciliation. `config :lasso, :block_publication, reconcile_interval_ms:` sets how often a node that manages no scope reads the journal; it defaults to `interval_ms`, so a node that changes no config polls as often as before. A node also reconciles right after each configuration push, so a newly configured `global` chain gets its scope without waiting for `reconcile_interval_ms`.
- `config :lasso, Lasso.RPC.HeadRecovery, scan: false` starts head recovery without its background scan, for an embedding host that drives head observations itself. The node then shares no accepted floors and answers no repair requests; see [Head recovery scan](docs/CONFIGURATION.md#head-recovery-scan).

### Changed

- **Base and Robinhood Chain defaults.** `base_bloxroute` and `robinhood_bloxroute` are no longer in the shipped public profile. By default, Base `eth_getLogs` ranges with more than 50,000 blocks between `fromBlock` and `toBlock` are now refused with that limit; before, the widest was 42,496. Nothing else stops working on either chain.
- **World Chain defaults.** `world_quicknode` is no longer in the shipped public profile. By default, World Chain `eth_getLogs` ranges with more than 98 blocks between `fromBlock` and `toBlock`, and `eth_getBlockReceipts`, no longer work. Add a provider that serves them to your own profile if you need either. Other World Chain reads go to `world_alchemy`, and recent blocks and state also to `world_blockvectra`.
- Standalone archives attach to a release per platform. The Linux archives are attached once every Linux check passes, and the macOS archive once its own checks pass, which can be later. Each archive keeps its own `.sha256` file and SBOM, and an attached file is never replaced. See [Standalone Archives](docs/DEPLOYMENT.md#standalone-archives).
- Lasso's own failures reach clients with fixed messages, such as `Network error: connection refused`, `WebSocket disconnected` and `Internal error` in place of `Unknown error`, and the `data.reason` of an unencodable request, `-32600` encode error or `-32600` request configuration error is the fixed `unencodable`, `encode_error` or `request_build_error`. A known payload reason such as `invalid_client_id` now reads without the leading colon.
- When an upstream answers with an HTTP error status and a body that is not JSON-RPC, the client's `data` carries that status, for every method. For most methods the error is `-32002` and Lasso logs the body's size and content type. For `eth_sendRawTransaction`, a bare `{"error": {"code": ..., "message": ...}}` body keeps the upstream's code and error message and drops the envelope's `data` except an integer `retry_after_ms`, any other body gives `-32000` with `Upstream server error` for a 5xx status or `Upstream rejected request` for a 4xx status other than 429, and `data` also holds Lasso's send hints and any retry delay from a `Retry-After` header or that `retry_after_ms`.
- An upstream's JSON-RPC error reaches HTTP and WebSocket clients, batch items included, with `<redacted>` in place of the provider's configured key, URL password, URL query values and header values of 8 or more characters, and URL path segments of 16 or more that are not a plain word such as `arbitrum-one-mainnet`. Revert data on code `3` and hex strings are returned as the upstream sent them. Lasso's error detail log lines, its WebSocket connect failure log line and the `error_message` of `[:lasso, :websocket, :connection_failed]` telemetry carry the same `<redacted>`.
- The dashboard's circuit breaker events, a breaker's last open error, the WebSocket subscription failure log lines, the WebSocket connection's log lines for client errors, exits and undecodable frames, the WebSocket close reason in logs and `[:lasso, :websocket, :disconnected]` telemetry, and a failed provider connectivity check carry `<redacted>` for the provider's configured values. The configured values also include a URL user of 8 or more characters, with or without a password, and the Basic credential made from URL userinfo, and a URL path segment of letters is left as it is only when each part between `-`, `_` or `.` has at most 15 letters. Values are replaced as configured, decoded, percent-encoded and with `/` escaped as `\/`, and before an error message or log detail is cut to length. Inspecting a `Lasso.JSONRPC.Error`, as a log line does, shows its code, category, provider and other fields, but not its `message`, `data` or `raw_response`. The crash reports of a WebSocket connection, its client and a transport registry show their providers and connection status without the providers' addresses, headers or configured values, and a WebSocket connection keeps its configured values in a form that inspects without them.
- When the chain identity check finds a provider on another chain, Lasso now refuses that provider's WebSocket reads too, not only its HTTP route, and keeps its `newHeads` head out of head rounds and the head snapshot. Its WebSocket reads go to another provider, or are refused if it is the only one, and new client subscriptions avoid it. This also applies when the provider's separate WebSocket address was on the right chain: refusing is safer than a wrong answer. While a provider is rejected, Lasso rechecks its identity every 5 minutes, or at its shorter configured interval, even when periodic identity checks are off. All three come back after a later check finds the right chain. Live subscriptions already on the provider stay where they are, and a subscription's failover can still choose it ([#799](https://github.com/jaxernst/lasso-rpc/issues/799)).
- A provider whose HTTP-polled head is more than an hour of blocks above its own last polled head, credited with the blocks made since that head was seen, or above every other provider's fresh head whose identity is not rejected, now gets a chain identity check at that poll instead of at its next scheduled one, 30 minutes apart by default. While the provider's `newHeads` is fresh, HTTP polls come at `http_backup_interval_ms`, so the check can wait that long; with `http_backup_interval_ms: 0`, a provider with fresh `newHeads` gets no early check. The check also runs when `chain_identity_interval_ms` is `0`, so a host that turned periodic identity checks off can see `eth_chainId` calls again, and they count against provider plans. Until the check answers, its head counts and it keeps its place as before. See [HTTP chain identity](docs/CONFIGURATION.md#http-chain-identity).

### Fixed

- **Subscriptions on Optimism, Unichain, World Chain and Robinhood Chain.** One provider on each of these chains in the shipped public profile now has a WebSocket address: `optimism_publicnode`, `unichain_publicnode`, `world_alchemy` and `robinhood_publicnode`, so `eth_subscribe` now works on these four chains too. Before, no provider on these chains had one, and every subscription failed. Lasso keeps a `newHeads` subscription open to each, as it does on other chains.
- **Where Optimism history starts.** The shipped public profile now declares it for two providers, both at block 105,235,063, the Bedrock upgrade: `optimism_sentio` for logs and `optimism_tenderly` for blocks, receipts and state, such as balances, calls and storage. Reads of older blocks go to the profile's other providers. If your own profile uses either endpoint, add the same `history_from`.
- A node that refuses a wide `eth_getLogs` in geth's words, `exceed maximum block range: 10000`, now counts as a block range refusal, so Lasso learns the node's log span limit. Before, the refusal wasn't recognised: Lasso still moved on to another upstream, but it never learned the limit, so every wide read kept trying that node first. It learns the same from `eth_getLogs is limited to 5,000 block range`, BlockPI's wording, from `eth_getLogs is limited to a 5,000 range`, and from `block range greater than 1000 max`. Each rule needs the number after the wording.
- **Base and Base Sepolia block time.** The shipped public profile and the Chainstack example set `block_time_ms` to 200, down from 2000, because both chains now make a block every 200 ms. Head comparison takes this value as the chain's real pace, so at 2000 it credited a tenth of the blocks an earlier answer had missed and could place a healthy upstream behind its peers. A subscription that moves to another upstream now recovers up to 150 missed blocks on Base, 30 seconds, instead of 100. With `head_policy` on, a Base floor now lasts 2.2 s instead of 4 s: one block plus the two-second agreement window. An upstream that is up to two seconds behind now counts as current, as on Arbitrum. Both files also set `lag_alert_threshold_blocks` to 20, up from 5, so the dashboard shows an upstream as lagging once it is more than 20 blocks, about four seconds, behind. If your own Base profile sets `block_time_ms: 2000`, change it to 200.
- An upstream reply to a request that spells `jsonrpc`, `id`, `result`, `error` or `method` in another case beside the exact name, such as `Result` beside `result`, is refused as an invalid envelope over HTTP and WebSocket, and the request fails over to another provider. Before, some JSON clients read a different answer than the one Lasso checked.
- `block N is beyond the latest block M of this node, retry later`, with N higher than M, is now classified as a block the provider hasn't reached instead of an unknown server error. For a state read at a numbered block, failover then puts providers known to be behind that block last.
- A provider that answers HTTP 502, 503 or 504 with a JSON-RPC error body carrying a server-range error code (-32099 to -32000) and wording Lasso does not recognize now counts as a server error and opens its circuit like one answering an HTML 5xx. Recognized wording, such as a rate limit or a revert, keeps its class, and a matching provider error rule still decides the class. On a provider shared by several profiles, a matching rule changes only the category the client sees; the breaker penalty and failover follow the server-error class. A method outside the send list that carries no signed bytes and is not replay-safe now returns Lasso's indeterminate error for such a reply instead of the upstream's JSON-RPC error. HTTP 500 is unchanged, because some nodes use it for ordinary call errors.
- An `eth_sendRawTransaction` that every provider's `request_budget` refuses over HTTP now returns the budget's own `-32005` error, with `reason: upstream_request_budget_exhausted` and `retry_after_ms`, as the other send methods and WebSocket upstreams already did. Before, the refusal was read as a transport failure and the send ended with a generic `-32000` "No available upstream" error and no retry time. Under a `sends` route the answer over HTTP is still `-32000` with `transaction_providers_unavailable`, and now carries the budget's `retry_after_ms`; over WebSocket it changes from `-32005` to that documented answer and keeps the retry time. The send is still never sent, so it is still safe to resend.
- An upstream WebSocket that closes before its 5-second stability mark with an application code of 3000 or above and a reason asking Lasso to slow down, such as 4008 "Too many connections", now waits the 60-second rate-limited delay before reconnecting, as a 1003 or 1008 close with the same reason already did at any time. Such a reason mentions a rate limit, "too many", a connection limit, capacity, overload or throttling, in any case. A 4429 close before the mark takes the delay with any reason, an empty one included. A close before the mark means the provider is refusing the connection; these closes used to reconnect at once on the ordinary backoff and keep hitting its limit. After the mark, such a close still reconnects at once, so a subscription on a lone provider usually survives it, and a provider that accepts each connection and closes it just after the mark is redialled 11 to 12 times a minute, as before. An authentication reason, such as 4429 "Unauthorized" or 4008 "Unauthorized: too many connections", parks the connection before the mark or after, as other authentication refusals do. While the socket waits, each subscription on it moves to another WebSocket provider for the chain if there is one; with none, Lasso retries the same provider for 30 seconds and then closes each client WebSocket subscribed through it with code 1011 "Lasso subscription continuity exhausted", because there is nothing to resubscribe to, so the client has to reconnect and subscribe again.
- Upstream HTTPS and WSS connections trust the operating system's root store, as OTP loads it, including roots an administrator added, such as a company's traffic-inspection root. Lasso passes no root list of its own. A root that OTP reads but mint 1.12.0 could not decode, such as one with a UTF-8 country name, no longer fails every upstream connection. Lasso reads the store at start, and OTP keeps a store that loads. If it is empty or unreadable and `public_key`'s `cacerts_path` is set, Lasso refuses to start and names the path and the reason. If `cacerts_path` is not set, Lasso starts, logs a warning and verifies against Mint's fallback, the castore root bundle; each new connection tries the operating system's store again, and once it can be read, new connections use it without a restart or a log line. No upstream connection is made unverified. mint is now 1.12.1, and castore is a direct dependency. See [Upstream TLS trust](docs/DEPLOYMENT.md#upstream-tls-trust).
- Five more shipped endpoints declare the `eth_getLogs` range their own errors state: PublicNode on Base (50,000 blocks, up from 42,496), Tenderly on Optimism (9,000) and Unichain (18,000), thirdweb on Arbitrum (1,000) and Base's own Sepolia endpoint (200). The private-sends example declares how far back PublicNode serves logs.
- `arbitrum_blast` in the shipped public profile declares the 10-block `eth_getLogs` range its own error states, so Lasso no longer sends it wider reads that it refuses.
- A JSON-RPC error with code `429` is a rate limit whatever its message, as HTTP 429 already was. Wording such as `Too many request, try again later` read as a server error, so it counted against the provider's circuit, and five of them opened it. The provider now rests until its `Retry-After`, or 30 seconds, and the request fails over without a circuit failure. Spent-allowance wording under code `429` is still read as definitive capacity, and explicit execution-revert or invalid-argument wording still outranks the code, so such an error still goes back to the caller.
- The whole message `request limit reached` is a rate limit under any code that is not definitive, so the provider rests and the request fails over. It read as a capability violation through the `limit reached` pattern. Only the whole message matches, ignoring case, surrounding whitespace and one trailing period, because the same words also end block-range and gas-limit wording, which keep their categories. Over HTTP 429 it was already a rate limit.
- An upstream that answered head polls while it failed every read stayed in rotation when fewer than the threshold's worth of reads reached it between two polls, because each poll success cleared the failed reads. A system request's success, such as a head poll's, now keeps a closed circuit's failure count when a client request has failed since the last success, and clears it otherwise; a client success still clears it. Reads that keep failing between polls therefore open the circuit at the threshold. A successful poll clears the accumulated failures if no client read failed since the previous successful poll. In one-minute CI runs with a poll every second, server errors opened the circuit 10 times at one failing read per second and never at one every 1.5 seconds. A request that fails at every provider can open backups that see only its failovers. In the CI workload where the primary then failed, 10 or 11 otherwise good reads went unserved, all within one cooldown of the backups opening. Every later good read succeeded. A half-open success from either still closes the circuit, so a recovered provider still returns on head polls alone, and the flapping cost once the circuit is open is the same (#682).
- When `Lasso.BlockPublication.Postgres.configure(key, "global", block_time_ms)` re-enables a disabled block publication scope, the scope adopts the configured roster in the same step. Until every member it would drop is fenced, that call refuses with `member_requires_fence`. Members that stay keep their boots, and the scope keeps its floor and fencing history. `Operator.enable/1` keeps the stored roster. Before, a scope whose roster no longer matched its configuration, for example after a replaced machine joined under a new member name, failed with `membership_mismatch` until fixed by hand.

### Removed

- `ethereum_llamarpc`, `robinhood_globalstake` and `arbitrum_tenderly` are no longer in the shipped public profile, because they no longer serve keyless requests. On Arbitrum, a recent `eth_getLogs` range over 3,000 blocks now gets `log_range_too_large` with the largest range Lasso can serve, without an upstream call, instead of reaching an endpoint that refuses it.

## [0.15.1] - 2026-12-23

### Fixed

- **Wide log reads on Base work again.** In 0.15.0 no endpoint in the shipped public profile accepted an `eth_getLogs` range over 976 blocks on Base, about three minutes, so Lasso refused it with `log_range_too_large`. PublicNode now serves them, and so does Tenderly up to 10,000 blocks. Ranges over 42,496 blocks are still refused.
- **Free endpoints' log limits.** Several shipped endpoints now accept much narrower `eth_getLogs` ranges than their settings said, so a wide read spent a call on a refusal before moving on. dRPC goes to 100 blocks on Ethereum, Arbitrum and three testnets (was 10,000), Nodies to 50 (was 500, or unset on Arbitrum) and Sentio to 100 (was 256). PublicNode now serves `eth_getLogs` on Ethereum, Base, Optimism and Unichain, and Flashbots on Ethereum, where the shipped profile had logs switched off. The Chainstack example follows for dRPC and PublicNode, and its Base list gains PublicNode and Tenderly with the same settings as the public profile.

## [0.15.0] - 2026-12-23

### Upgrade notes

- **Circuit cooldown.** The circuit breaker's default cooldown, `recovery_timeout`, is now 1 second plus up to 5% jitter, down from 60 seconds, and it no longer doubles after a failed half-open trial: every open waits the same cooldown, including a `recovery_timeout` you set yourself. One successful half-open attempt closes a circuit, whatever opened it. The settings `success_threshold`, `category_recovery_timeouts` and `max_recovery_timeout` are removed. Setting them has no effect and Lasso logs no warning, so remove them from `config :lasso, :circuit_breaker`. Connection failures, which had their own 1-second cooldown, now wait `recovery_timeout` too.
- **WebSocket reconnect rate.** Once reconnect backoff reaches its 10-second cap, each wait is drawn between 6 and 10 seconds, allowing at most 10 reconnects per minute at the cap. With the 5-second `reconnect_interval`, the first minute after a drop can hold 11, counting the immediate reconnect. Once a connection has stayed up for 5 seconds the backoff resets and the next reconnect after a drop is immediate, so a provider that closes each connection just after the mark is redialed up to 12 times a minute.
- **`/priority` and a hung first provider.** If the first provider stays eligible, `/priority` keeps sending reads to it first even when a lower-priority peer is faster. For a replay-safe read with a fallback, the first attempt normally gets 60% of the remaining request time. With the full default budget available, that is about 600 ms for `eth_blockNumber`, `net_version` and `web3_clientVersion`, 1.2 s for `eth_getBalance`, `eth_getTransactionCount`, `eth_getCode`, `eth_gasPrice`, `eth_getTransactionByHash`, `eth_getBlockByNumber` and `eth_getBlockByHash`, 1.8 s for `eth_getTransactionReceipt`, 3 s for `eth_call`, `eth_estimateGas` and `eth_getLogs`, 6 s for `eth_getProof` and other replay-safe reads using the fallback timeout, and 18 s for `debug_traceTransaction`. Set method budgets with `config :lasso, :method_timeouts`. Read timeouts alone leave a closed circuit closed. Under steady traffic with probes immediately eligible, two consecutive HTTP `eth_chainId` probe timeouts can open the HTTP circuit about 10 to 12 seconds after the first read timeout. That is a best case. Probe backoff, rate limits and admission leave no fixed worst-case time. If the provider keeps answering probes while its reads hang, eligible reads can keep spending their first attempt there.
- **Half-open timeouts are neutral.** A request that times out while holding the half-open lease releases it and leaves the circuit half-open for the next caller. One success still closes the circuit, and server and network errors still reopen it. In CI, the harness offered 50 reads per second to a provider that hung on reads, polls and probes. With no eligible peer and a 3-second budget, about 20 callers a minute waited on that provider under the neutral rule, compared with about 15 in the build that counted half-open timeouts. At 150 ms the measured rates were 325 and 49 callers a minute, or 6.6 times as many under the neutral rule. With a healthy peer, neither build sent a waiting caller to the hung provider in that scenario. When the provider first refused connections and then hung, both builds sent one waiting caller in the 45-second measurement. Releasing the lease lets a caller with enough time recover a slow provider after a shorter trial expires. In a separate CI case with one 400 ms provider and repeated 150 ms callers, a caller with a 2-second budget was served 421 ms after the first short timeout, compared with 1,436 ms in the counted build.
- **Fleet rows are structs.** Instance rows and socket rows in `Lasso.Fleet.SystemView` and the `{:fleet_updated, view}` message are now `Lasso.Fleet.Instance` and `Lasso.Fleet.Socket` structs, whose `inspect/1` omits endpoints and credentials. Dot access, `Map.get/2`, `Map.fetch/2` and `instance[:key]` work as before. `Enum` over a row, `Jason.encode/1`, `==` against a plain map and `socket[:key]` do not, and `Map.keys/1` now includes `:__struct__`.

### Added

- A head policy emits `[:lasso, :rpc, :head_policy, :refused]` with its reason, mode, profile and chain for each upstream answer or block choice it refuses. See [Telemetry](docs/OBSERVABILITY.md#telemetry).
- `LassoWeb.RPCSocket.close/3` and a delivery refusal `{:close, reason, opts}` take `code:`, a sendable WebSocket close code, and `frame:`, one text frame the client receives before the CLOSE frame. Without options a host close is unchanged: code 1008 and no frame.
- The trial kit gives every result a verdict. Runs without a spec are labeled exploratory. A qualification spec in `scripts/trial/qualify/` (`QUALIFY=<name>`) declares its required scenarios, candidates, comparison arms, repeats and checks, and the run passes, fails or reports incomplete with a list of the missing evidence. Results record the kit commit, Lasso build, scenario definition, seed and settings. They report answered requests, JSON-RPC results and wrong results separately, and count all observed upstream calls, including monitoring. Endpoint URLs and commands are left out of `results.json` and `tables.md`. The new C1 scenario is a negative control that omits one known log.
- The trial kit scores synthetic workloads: `node scripts/trial/workload.mjs run <spec>` reports the share of scheduled latest-state reads answered fresh, correct and within the spec's deadline, with every upstream call, client and background, counted against one allowance and checked against a receipt the mock upstreams write. Three pinned specs ship: `latest-reads` (healthy, lagging, bursty-block, stalled, outage and intermittent-hang cases, plus a read-rate sweep), `hang-and-lag` and `rotating-lag`. The kit gains sticky `fallback-last` clients with a chosen first upstream and attempt timeout, and scenarios can set their own block pattern.
- The trial kit's `latest-reads-v2` workload binds each balance, nonce and call answer to its read's input as well as its block, and credits only the exact answer for the input the schedule gave the read, so an answer delivered to another read at the same block scores as wrong. A run whose mocks answered with the block alone is inconclusive under it. `latest-reads` and its results are unchanged.
- The trial kit's `scripts/trial/live.sh` runs Lasso, a pinned baseline router and client, and each upstream alone against Ethereum mainnet through one recording proxy, on three read-only app workloads, and writes a schema-checked `summary.json` with the raw call evidence, frozen configs and provenance. `node scripts/trial/live/rescore.mjs` scores a finished run again with the current scoring code. See [Live mainnet comparison](scripts/trial/README.md#live-mainnet-comparison).
- Fleet sources can publish profiles with opaque host scopes and resolve slugs within those scopes.
- `RequestOptions.exclude_providers` lists providers a request may not reach, for a read that must be served by a different provider than one already seen. Selection, failover and declared refusals skip them, and the route is never widened. A strict pin to an excluded provider is refused before dispatch with `-32602` and `reason: provider_excluded`, and excluding every provider returns the usual no-eligible-provider error. Neither sends upstream.
- `Lasso.Diagnostics.drain_projections/1` waits, within a timeout, until no execution projection lane on the node holds queued work, so a test or an operator can wait for projection without polling. Lanes still drop facts on expiry, sink failure or restart, so an empty queue does not mean every fact was applied. `Lasso.Core.ProjectionDispatcher.lanes/2` lists a dispatcher's lanes by sink class.
- `Lasso.Providers.list_providers/2` reports each provider's `instance_id`.
- `Lasso.Fleet.Source.preflight/1` validates documents without publishing them and returns each document's result keyed by exact profile ID. Whole-fleet checks still reject duplicate IDs and scoped slug collisions.
- `Lasso.Fleet.Projection` lets a host attach an immutable projection to each fleet generation before the build starts any worker. A builder error, a raise or `{:ok, nil}` rejects the build without consuming its revision; nil is reserved for no builder. Configure it with `:lasso, :fleet_projection`.
- `Lasso.RPC.ProviderCapacity` dispatch, connection and subscription facts carry `projection`, the host projection of the publication each acquisition captured.
- An optional `:reply_callback` lets a host rewrite each client reply to an HTTP or WebSocket request or batch item before it is serialized, after its Outcome is fixed. Its context names the profile the request path named, the producing provider and whether the reply was relayed. It returns the reply unchanged, `{:ok, json_value}` or `{:error, error}`, and a returned value is encoded once and delivered as those bytes; any other return, an encoding failure or a raise delivers results unchanged and errors as a generic `Internal error` with the original code, and emits `[:lasso, :rpc, :reply, :hook, :failure]`.
- Instances that share a WebSocket URL and credentials but differ in their HTTP URL share one upstream socket and one connection lease. `Lasso.Providers.Catalog.physical_sockets/0` lists each socket with its attached instances, `Lasso.Providers.Catalog.ws_socket_id/1` names an instance's socket, and connection and subscription capacity acquires carry a `socket` fact.
- `:lasso, :custom_origin_resolver` chooses the address each new upstream HTTP connection dials, as it already did for upstream WebSocket connections. The hostname keeps its `Host` header, SNI, certificate check, pool and admission key, and neither Lasso's metrics and evidence nor Finch telemetry carry a resolved address. A refusal fails the connection before anything is sent, and an IP-literal origin is checked on every send and dialed only when the resolver's answer contains its address. Set it before Lasso starts; Lasso refuses to start with a resolver under OTP's `socket` backend. See [Upstream address pinning](docs/ARCHITECTURE.md#upstream-address-pinning).

### Changed

- `lasso_provider_head_observed` is 1 while the provider has a fresh head observation on any transport. It used to be 1 only while a head lag sample existed, so the live peer of an upstream that stopped answering read 0 alongside it, and a profile with one upstream always read 0. A rule on `lasso_provider_head_observed == 0` now fires only for the provider whose own observation went stale.
- With `head_policy` on and `block_time_ms` unset on a chain Lasso ships, the floor lifetime now follows the shipped block time: on Arbitrum One it goes from 14 s to 2.25 s. Set `block_time_ms` to choose the lifetime yourself.
- `ChainRegistry` block times now match the shipped profile, so BNB Smart Chain reads 450 instead of 3000 and Tempo 540 instead of 500. Registry chains Lasso does not ship keep their values, which never affect routing.
- The circuit breaker's default cooldown is now 1 second, plus up to 5% jitter, down from 60 seconds. Each counted half-open failure reopens the circuit for the configured cooldown. Repeated opens use the same cooldown. A request timeout releases the half-open lease. The first successful trial closes the circuit. On HTTP, two consecutive probe timeouts can reopen it. Under steady traffic with probes immediately eligible, that can take about 10 to 12 seconds after the first request timeout. With no other eligible route and a 3-second attempt budget, a provider that accepts reads and hangs can keep one caller after another waiting, about 20 a minute per node and circuit while half-open. Counting each timeout allowed about 15 a minute with the default cooldown. If a circuit opened on pre-send connection failures, a trial that connects and then times out gives up its normal routing priority. Subsequent reads prefer eligible closed peers.
- One successful half-open attempt closes a circuit of any failure class, where an HTTP circuit opened by anything other than pre-send connection failures needed two successes in a row. A recovered provider slower than some callers' budgets now returns to service on its first success. The cost falls on callers whose budget is shorter than that provider's latency: they now wait out their attempt's share of the budget on it and then fail unless another provider answers, where before they were refused at once. Head polls and other system requests sent through the request pipeline close a circuit on one success too; the probe coordinator's `eth_chainId` probes still never do. A provider that fails after one success makes the circuit flap: each time failures reopen it, at least 5 server-error attempts or 3 connection-failure attempts have failed, and attempts already in flight can add more. One that fails reads while its head polls succeed, if each poll closes the circuit and enough reads fail to reopen it before the next, costs at least about 25 failed attempts a minute at a 12-second poll and 60 at the 5-second floor of the default interval (15 and 36 for connection failures), against about 4 a minute before, and a shorter configured `http_heads_interval_ms` raises that in proportion. Reads on failover routes are retried on the next provider, and the caller sees added latency rather than the failure if it answers within the remaining budget. One that hangs on reads after one success keeps callers waiting out their attempt's share of the budget until two consecutive probe timeouts reopen the circuit, and stays in rotation if it keeps answering `eth_chainId`.
- WebSocket reconnects back off to at most 10 seconds instead of 30, and each wait is drawn between three fifths of the backoff delay and the full delay instead of adding up to 1 second. The cap also applies when `reconnect_interval` is above 10 seconds. A drop while the circuit is open no longer holds the reconnect to a fixed 10 to 15 seconds, and the WS circuit's cooldown, which reconnects also wait out, is the same 1 second as every other circuit instead of 60 seconds doubling up to 10 minutes. At the cap a socket whose upstream stays down waits 6 to 10 seconds between attempts, at most 10 a minute, so the next reconnect is scheduled within 10 seconds, and with a `recovery_timeout` under about 5.7 seconds the circuit is no longer open when it comes due. Resubscription requires a successful connection, and a fresh circuit open or the rate-limited wait can still delay it. An upstream that accepts connections and drops them before the 5-second stability mark sees a connect every 6 to 10 seconds for as long as that lasts, up to 10 a minute, where before it saw about one per WS circuit cooldown. The 30-second floor after a rate-limited reconnect and the 5-minute backoff after the last allowed attempt are unchanged.
- The "All circuits open, retry after Ns" message rounds the wait up to whole seconds, so it never states a shorter wait than `retry_after_ms`. With the cooldown's jitter, a refusal with 1,001 to 1,050 ms remaining says 2 s; `retry_after_ms` carries the exact wait.
- Lasso now checks `eth_getLogs` replies against the requested filter during response validation: contract addresses, topic positions, numeric block bounds and block hash. A confirmed mismatch rejects the entire reply. If the existing routing policy and send budget allow another attempt, Lasso tries another provider. Otherwise the caller gets an error. A filter mismatch leaves the circuit breaker unchanged. An ambiguous or unreadable constraint is left unchecked. A confirmed mismatch on another constraint still rejects the reply. A rejection emits `[:lasso, :upstream, :log_filter_check]` as `:mismatch`, and a reply value that left a constraint unchecked emits it as `:unverified`. See [Log filter check](docs/ARCHITECTURE.md#log-filter-check) for limits.
- Opt-in client metadata for a successful `eth_getLogs` answer now includes `log_check`. Its `filter_match` field is `matched`, `partial` or `unverified`, taken from the check on the reply Lasso served; an answer the reply callback replaced is `unverified`. Its `completeness`, `log_contents` and `canonicality` fields are always `unverified`. The terminal Outcome records the served reply's verdict as `log_filter_check`.
- A physical socket connects only once the committed publication holds it. A request pinned to one provider that can use only WebSocket waits within its deadline for a committed socket's first connect instead of being refused, and a pinned request that can also use HTTP goes over HTTP. Unpinned selection still considers only connected sockets.
- A stream backfill excludes a failed source only while its provider ID still names the instance that failed, so a replacement under that ID is selectable, and a source withdrawn mid-run leaves the range waiting for a current source within the recovery deadline.
- A new upstream subscription for an instance the committed publication no longer attaches to its socket, or that the subscriber's provider no longer names, is refused before any capacity call or `eth_subscribe`, and the stream subscribes on a current instance.
- Owned work (a transaction confirmation, a stale hedge or a backfill read) whose profile no longer routes its chain is refused instead of borrowing its owner's channel.
- The Outcome of a WebSocket `eth_subscribe` or `eth_unsubscribe` request carries its admitted service and effective profiles, so its `lasso_meta` names the profile like other replies.
- When a WebSocket batch's serialized reply finds no response-byte capacity, each answered item's Outcome keeps its original upstream facts (`served_provider`, `attempts`, `upstream_kind`) and records the `-32000` error the client received as its `error_code`, `error_category` and `ending`. Such a read is never billable.
- The trial kit checks mock `eth_getLogs` results exactly: each log must match the one the mock chain holds in that slot, including topics, data, hashes and the `removed` flag, so a same-count substitution fails as `logs_wrong_content`. A wrong address now reports as `logs_wrong_content` instead of `logs_wrong_address`.
- Each physical socket owns one WS circuit breaker, keyed `{socket_id, :ws}` and supervised with the socket. `Lasso.Core.Support.CircuitBreaker.owner/1` resolves the breaker that judges an instance's transport. WS circuit metrics and events keep their per-instance labels, and withdrawing one attached instance leaves the shared breaker as it was.
- A physical socket stores its connection status once, under its socket ID. `Lasso.Providers.InstanceState.read_ws_status/1` resolves an attached instance to its socket, `InstanceState.read_socket_status/1` reads a socket by ID, and the status clears when the socket retires.
- Circuit breakers no longer mirror their state into `{:circuit, id, transport}` rows of `:lasso_instance_state`; read the breaker snapshot instead. `Lasso.Core.Support.CircuitBreaker.signal_recovery_cast/1`, which had no effect, is removed.
- `Lasso.RPC.Transport.WebSocket.Connection.request` takes the physical socket ID before the attached instance whose request budget it charges, and `Connection.via_socket/1` names a socket directly.
- WebSocket connection telemetry and the upstream subscription events identify the physical socket. Connection events carry the socket ID as `provider_id`, which Prometheus exposes as the `instance_id` label, and `[:lasso, :upstream_subscriptions, _]` events carry `socket_id` in place of `instance_id`. The two IDs differ for a provider with both an HTTP and a WebSocket URL.
- Local JSON-RPC Outcomes report the admitted profile on HTTP and WebSocket, including notifications and invalid requests.
- Fleet profile IDs are exact, including IDs that match a standalone slug alias. Fleet sources reject scope changes on live IDs with `:profile_scope_changed` without consuming the revision.
- Standalone HTTP and WebSocket routes use the resolved system profile ID when it differs from the URL slug.
- Hosts must use a new profile ID when changing scopes, including after withdrawal. The fleet rejects live scope changes. HTTP and WebSocket routing fail closed if a host reuses an ID under another scope.
- Fleet sources accept empty binary profile names. The dashboard uses the profile ID as the label when the name is empty.
- An open dashboard follows the system fleet when its selected profile is withdrawn and when system profiles return.
- Hosts on Telemetry.Metrics 1.x can depend on Lasso.
- After a successful probe triggered by a request timeout, the upstream's next timeout-triggered identity probe waits its chain-identity interval, at least 2 s and at most 60 s. An upstream that answers probes while its reads keep timing out now gets about one such probe per interval instead of one every 2 s, so it receives fewer identity probes. Scheduled probes and probes after a failed probe keep their current timing.
- On Base, the shipped public profile limits `base_pocket`'s `eth_getLogs` history to the last 750 blocks, what it reliably serves. Older log reads go to the Base providers with no declared log limit. Its other reads are unchanged.

### Removed

- The circuit breaker settings `success_threshold`, `category_recovery_timeouts` and `max_recovery_timeout`. Setting any of them has no effect, and Lasso does not warn about it; remove them from `config :lasso, :circuit_breaker`. `recovery_timeout` is the only cooldown, so connection failures now use the same cooldown as every other class.
- `Lasso.Core.Support.CircuitBreaker.signal_recovery/1`, which left the circuit unchanged.
- The `jitter_ms` measurement of `[:lasso, :websocket, :reconnect_scheduled]`. `delay_ms` is the wait actually scheduled.
- The `circuit_state: :open` metadata of `[:lasso, :websocket, :reconnect_scheduled]`, which marked the 10 to 15 second hold after a drop while the circuit was open. That hold is gone.

### Security

- **Provider credentials in crash reports.** Every release before 0.15.0 is affected: a crash report or an `inspect/1` of fleet or transport data could print provider credentials in full. That covers provider header values, including the `Authorization` header Lasso builds from `api_key` or from URL userinfo; `api_key`, `auth_headers` and `credentials`; and keys in an endpoint's path or query. Lasso's console formatters reduce a full URL in a log line to its origin, but they did not mask header values, the `api_key` in the default text format, or the path and query the HTTP transport stores apart from the URL. This happened only when a process holding that data crashed or was inspected. 0.15.0 leaves these fields out when Lasso's own provider data is inspected or printed in a crash report. Save your current logs before you upgrade: recreating a Docker container deletes them, so you couldn't check them afterwards. On Kubernetes, run `kubectl logs <pod> --all-containers > lasso-old-<pod>.log` once for each pod, and if the pod has restarted, run it again with `--previous` into a second file, such as `lasso-old-<pod>-previous.log`, because the second run would otherwise overwrite the first. If you configure provider credentials in headers, `api_key` or endpoint URLs, check your logs and anywhere they were copied (log collectors, error trackers, support tickets) for crash reports containing provider configuration. Search by field name, such as `headers:`, `api_key:`, `path:`, `query:` or each provider's own header names, never by the key itself. Replace any key that may have reached a place others can read.
- **What 0.15.0 still does not hide.** The values remain in memory and can still appear in:
  - `inspect` with `structs: false`, including in IEx;
  - `:observer` and other OTP views of process state;
  - an Erlang crash dump. A VM crash writes `erl_crash.dump` into Lasso's working directory with raw memory, keys included. Set `ERL_CRASH_DUMP` to a protected path, or `ERL_CRASH_DUMP_BYTES=0` to turn dumps off;
  - an error that prints a raw provider configuration map, such as one your host code passes to Lasso, or a crash of the WebSocket client while it is connecting;
  - your own `:telemetry` handlers on Finch events, such as OpenTelemetry instrumentation, which receive each full upstream request by design, headers and URL included.
- mint is 1.12.0, hpax 1.1.1, decimal 3.2.1, Phoenix LiveView 1.1.36 and Postgrex 0.23.1, which fix their published advisories. The mint fix restores the hostname check for TLS chains that end at an end-entity certificate in the trust store.
- Plug is 1.21.0, which fixes EEF-CVE-2026-155471: `Plug.Upload` created its temporary directory so that other local users could read uploaded files. Request size limits are unchanged; the generic 413 body on non-RPC paths now reads `Content Too Large`.

### Fixed

- `eth_getLogs` works on BNB Smart Chain with the bundled public profile. The profile blocked it on all four endpoints, so every logs read failed with `-32601`, though PublicNode serves recent logs.
- On a fast chain, a profile that leaves out `block_time_ms` no longer sends reads of new blocks to its last-resort provider first. Lasso assumed 12 s blocks, which made a healthy provider polled a moment ago look behind; it now compares heads at the block time it ships for the chain in `config/profiles/public.yml`. In a rerun after a 75 s warm-up, a last-resort provider with background observations off served 20 to 29 of 30 such reads on Base and Arbitrum before the change and none after. An explicit `block_time_ms` still wins, and head-poll intervals and observation freshness still follow only the profile's own value, so background calls do not change. Dashboard lag figures and `blocks_behind` for such chains shift to the shipped block time, and the shipped testnet profile now compares heads at the shipped testnet block times. On a shipped fast chain with `block_time_ms` unset, the reference freshness window also drops from 48 s to 30 s. A chain Lasso ships no block time for behaves as before; if it has at least two upstreams, Lasso logs a warning naming `block_time_ms` when the node first publishes the chain, and again after its configuration changes or the node restarts, not each time another profile is published.
- An old read no longer fails behind three upstreams that refuse it with an exact history refusal when an archive upstream could answer. An exact refusal is an old-block-window refusal, code `4444` `pruned history unavailable` from geth or reth, with or without reth's requested and earliest block numbers, or `-32000` `old data not available due to pruning` from Erigon, with or without its available-from block; a text that names both blocks counts only when the requested block is below the earliest served one. The client match is case-sensitive and covers the whole message. On a replay-safe state, proof, trace or logs read selected by block hash, or whose lowest block is a fixed number (a block number, or a range starting at one), such a refusal leaves the read's three-send budget unspent, even when no head reference is qualified, such as just after start or while upstream heads disagree. With a qualified head, a refusal of a block above it still spends a send. Erigon's text is newly recognized for state, proof and trace reads: before, it matched none of their history wordings, so an old `eth_getBalance` behind three Erigon full nodes stopped at three sends. State, proof and trace reads keep their broad wordings, such as `missing trie node`, but those still need a block hash or a lowest block below the qualified head, because a syncing node can say them about a recent block; logs reads accept no broad wording. Reads of `latest`, `safe`, `finalized` and other moving tags keep the ordinary send cap. The deadline and the cursor's 10-channel limit still bound the read, so one such read makes at most 10 sends, or at most 16, the candidate admission cap, if a catalog change rebuilds its candidates mid-read. Block and receipt reads, range-limit, rate-limit, timeout and unrecognized errors still spend a send.
- Each provider that refuses a state, proof, trace or logs read for pruned history is asked at most once: its other transport is skipped for the rest of the read. An HTTP timeout leaves the provider's WebSocket channel eligible if the read still has send budget. Learned historical depth moves shallow providers later in the walk, but if every provider refuses, an old logs read can still send once per provider ID it reaches on each read, up to 10 sends or until its deadline expires, where it used to stop at three; old state reads already did. A read whose refusals are slow can run out its deadline first and answer a deadline error (`Request timeout` or `Request deadline exhausted`) where it used to return the refusal.
- `lasso_provider_head_lag_blocks` now measures the head-round lag routing uses for moving-head reads: how many blocks each provider is behind the latest head round's mark, after crediting the blocks the configured block time fits between their answers. It used to compare each provider with a qualified reference head, which two upstreams that disagree never form, so on a two-upstream chain a provider whose head froze lost its sample within seconds and a lag alert never fired. A frozen provider's lag now grows for as long as the freeze lasts and returns to 0 once it catches up. With three or more upstreams the values can differ by about a block from before. A profile with one observing upstream still has no sample. [One upstream falls behind the head](docs/PROMETHEUS.md#one-upstream-falls-behind-the-head) gives the pair of alert rules to use.
- A circuit opened while a half-open attempt was still running, by a probe timeout or a failure from another request, kept refusing every request as busy until that attempt's deadline, up to 45 seconds for the slowest methods. The next half-open attempt now takes over the lease.
- After every provider for a chain failed long enough to open its circuit, Lasso kept refusing requests with "All circuits open" for up to the full 60-second cooldown after the providers recovered, and longer after repeated failed trials. Now the next eligible request after the one-second cooldown can test recovery.
- Lasso keeps an idle client connection open for 65 seconds instead of 5. Node.js HTTP clients commonly hold idle sockets for 5 seconds too, so a request could land as Lasso closed the connection and fail with `socket hang up`. On shutdown Lasso now drains connections for up to 20 seconds instead of 30, so it can stop cleanly inside a 30-second container grace period.
- A WebSocket batch whose owner exits after the batch settles but before the socket adopts its reply bytes still answers each item with the bounded `-32000` owner error, but each item's Outcome now keeps `served_provider`, `attempts` and `upstream_kind`, and the reply callback is no longer called a second time for each item.
- `GET /api/metrics/:chain` lists every configured provider in `providers`, including one with no retained call, with its current circuit states, `head_lag` and `blocks_behind`. A removed provider is no longer listed there, though the chain totals still count its retained calls.
- The trial kit's workload scorer treats a log line cut mid-write as incomplete evidence and marks the run inconclusive, where it used to stop with an error.
- Upstream TLS connections trust only the operating system roots that decode, so a root Mint cannot decode, such as some device-management roots, no longer fails every HTTPS and WSS upstream.
- Lasso recognizes three old-block refusals as history limits: `-32002` with the keyless recent-block window, `-32601` with the public endpoint's recent-block window, and `-32602` with the matching historical-state-window message in its error data. These refusals previously triggered a credential alert, a method-not-found error or an invalid-params error, respectively. A matching refusal permits failover to another eligible provider within the request's deadline and budget, without penalizing the provider for its history limit.
- A provider whose head is measured more than the agreement band behind its peers is deferred for blocks above its newest observed head, instead of being credited up to the requested block by observation age and answering `null` or empty logs for a block its peers have.
- An `eth_blockNumber` answer at the stored height keeps the stored block hash and its freshness window, so a provider on a minority block is no longer tried first again after a height-only report.
- A crash loop in an observer (cluster discovery, topology, telemetry polling, Prometheus, benchmark persistence and similar) restarts only that observer after a backoff. It can no longer exhaust the engine's restart budget and restart the HTTP endpoint.
- With durable block publication enabled, a block probe whose read completed under a different routing profile than the one it requested binds its evidence to the provider that answered, where it used to fail with `provider_binding_unavailable`.
- `bin/lasso --help`, `-h` and `help` list Lasso's own commands (`start`, `check-config`, `reload`, `version`) and the docs location, then exit 0.
- The dashboard's Provider Details no longer shows a "Failures: N/5 threshold" line that could disagree with the circuit breaker state shown beside it.
- The trial kit's default port block starts at 24000, below the Linux and macOS ephemeral port ranges.
- Over WebSocket, Lasso no longer keeps sending `latest` reads to a provider whose HTTP polls show it behind. A WebSocket route with no fresh head of its own, because the provider has no `newHeads` subscription or its feed went quiet and its last head expired, read as unknown and kept its strategy place, though the same provider's HTTP polls showed it behind. Such a route is now judged by the provider's fresh HTTP evidence, and an HTTP route without its own by fresh WebSocket evidence. If only the WebSocket is stuck while the provider's HTTP keeps up, Lasso still uses it: once a quiet feed goes `new_heads_staleness_threshold_ms` (35 s by default) without a head, the provider's rounds use its HTTP polls, which show it current. A feed that keeps sending heads at an old height is never marked stale, so rounds measure the provider by those heads and defer both of its routes. Stale evidence is never borrowed, so a WebSocket route returns to its place once its failing HTTP polls' evidence expires. At a fixed block, a route whose own observation already reached the block keeps its unknown verdict, and a route borrows no evidence below its own last height, which most likely comes from a different backend. The `learning_decision` head explanation names the transport whose observation judged each route in `observation_transport`.
- Three provider limits are capability refusals, which fail over to another provider: code `27` `Unknown state. First available state is N` for state older than a gateway holds, `-32611` `rejected due to request filter settings` for a method a gateway filters, and `-38026`, which geth, Reth and Nethermind return for a request over a limit the server sets, such as too many simulated blocks. They were unclassified, so only a request that is safe to replay failed over on them. They do not count against the provider's circuit breaker. When every provider refuses, the client gets the last provider's error unchanged, after up to three sends.
- A disabled method fails over to another provider: `Method X not allowed` and Nethermind's `is found but the namespace ... is disabled`, both under `-32600`, and `custom tracers are not allowed` under `-32602`. They were read as the client's invalid request or invalid params and stopped at the first provider. The method wording needs a namespaced method name, such as `debug_traceTransaction`, and under `-32600` a message that also says `invalid param` keeps its invalid-request meaning.
- An `eth_getLogs` filter with no `address` that a provider refuses with `-32602` `invalid argument 0: missing required field 'address' for log filter` fails over to a provider that serves it, as one refused with `-32701` `Please specify an address in your request` already did. The `invalid argument` wording made it the client's invalid params, so it stopped at the first provider. When every provider refuses, the client gets the last refusal after up to three sends. Other argument errors, including a malformed address, still stop at the first provider.
- A gateway's code `1` refusal, `no available upstreams to process a request. Cause - ...`, is classified by the causes it lists. It was unclassified, so only a request that is safe to replay failed over on it. When it names an upstream whose head is below the block, it reads as a block that provider has not reached, like `header not found`. When it names an upstream whose oldest retained data is above the block, it reads as a provider limit, and when every upstream it names, in a list under 200 bytes, refuses for `STATE`, it is also a pruned-state refusal, like geth's `missing trie node`. Nethermind's `-32002` `No state available for block N` is a pruned-state refusal too; it used to count as a server error against the provider's circuit breaker. A pruned-state refusal of a block below the qualified head leaves the read's send budget unspent, so an old state read can reach an archive behind several such providers, and repeated refusals teach the provider's state depth at the refused block, so later reads of that age try another provider first. The bound the gateway names is not learned, since it serves some blocks below it. Without a qualified head, these refusals keep the ordinary three-send cap.

## [0.14.0] - 2026-12-11

### Added

- Hosts can run Lasso as a Mix dependency. `Lasso.Supervisor` supervises the routing engine, and `LassoWeb.RPCIngress` mounts Lasso's HTTP, batch and WebSocket ingress in the host's own Phoenix endpoint. See [Running Lasso inside a host application](docs/ARCHITECTURE.md#running-lasso-inside-a-host-application).
- `LassoWeb.RPC.Admission` lets a host authorize WebSocket upgrades, messages and subscription deliveries; grants return `{:ok, route, actor_scope}`. An HTTP host plug selects the route and actor scope through the connection's private fields. The opaque actor scope is carried on Outcomes and never reaches clients.
- `Lasso.RPC.ProviderCapacity` lets a host apply shared provider capacity limits to dispatch, physical WebSocket connections and reconnects, subscriptions, and whole discovery runs.
- An optional `:outcome_callback` receives one body-free terminal Outcome per request or batch item, and one per rejected HTTP or WebSocket envelope.
- `Lasso.Fleet.Source.push/2` publishes revisioned profiles and acknowledges completed withdrawals.
- WebSocket endpoints accept JSON-RPC batch messages and return one response array.

With no host hook configured, routing, replies and wire bytes are unchanged.

### Security

- Updated Phoenix to 1.8.18 for EEF-CVE-2026-121807, and Cowboy, Cowlib and Ranch to releases that fix EEF-CVE-2026-115701, EEF-CVE-2026-113431, EEF-CVE-2026-43966 and EEF-CVE-2026-43969. `mix hex.audit` no longer ignores any advisory, and a public node no longer needs an HTTP/1.1 proxy to avoid them.

### Removed

- Removed `ConfigStore.register_chain_runtime/3` and `unregister_chain_runtime/2`.
  Load chains through profile documents with `ConfigStore.inject_profile/1`
  or `ConfigStore.update_profile/1`.

### Changed

- Committed profile and catalog reads survive a restart of the fleet commit serializer.
- YAML reloads, runtime provider APIs and `Lasso.Fleet.Source.push/2` publish through one Publisher.
  Routing keeps serving the committed fleet if the source or Publisher exhausts its restart budget.
  Withdrawal acknowledgements cover cleanup outstanding at the revision's commit.
- Declare provider history by resource with `limits.history_from`. Legacy YAML
  still loads. Partial legacy method lists leave the affected resource
  undeclared and emit a migration warning. The shipped profiles declare
  resource-wide limits where established. Sepolia PublicNode leaves trace
  and debug undeclared.
- Both block-hash selector forms keep finite-history providers eligible and
  defer them within their availability tier. An explicit provider pin still
  goes first when eligible. This restores fallback for
  hash-object reads and changes the order for bare hashes.
- An upstream's error claim is no longer checked against a second upstream. Lasso returns the upstream's error or continues failover as it would for any error.
- A `null` block or empty logs answer that arrives in time is now served when Lasso skips the missing-block retry, even if Lasso's own work after it runs past the deadline. Before, it could become a deadline error.
- After an upstream reports a missing numeric block on a fixed-block state read, Lasso can move candidates whose fresh head is below the block to the end of the next eight candidates. This reorders failover within the same dispatch budget. A read can still use the whole budget.
- Every request, signed transaction sends included, now runs on one request runner over the pure routing core, and the previous request walk is deleted. Replies and upstream sends match v0.13.0 apart from the items below.
- When a request ends at its send limit with candidates still unused, `lasso_rpc_failovers_total`, `lasso_meta.retries` and the routing decision's candidate admission count no longer count the candidate the limit blocked. They used to count one failover more than was sent.
- A request that ends at its send limit answers with its last upstream error, even when the next candidate would also have run out of deadline or candidate budget. Before, Lasso could answer with its own "deadline exhausted" or "candidate budget exhausted" error in that case.
- When Lasso answers with an error held from an earlier attempt, such as a log range limit or a relay's capacity refusal, `lasso_meta` and the routing decision name the upstream whose error is served. They used to name the last upstream tried.
- A log read whose last attempt hit a range limit records `log_range_limit` as its exhaustion category, where it recorded the upstream's own category.

### Fixed

- WebSocket batch notifications publish their Outcome at completion, even if the socket closes before later items finish.
- A stale-route measurement hedge is skipped when the configuration changed after its read's route was chosen. It no longer sends to an attachment that revision withdrew from the profile that triggered it.
- A signed send that ends at its send limit keeps the upstream's own retry flag and `next_action`. Lasso used to clear them when another route was left, even though the error's `next_action` says the same signed transaction is safe to resend.
- A signed send that ends at its send limit on an invalid or empty upstream body answers `-32000 Invalid upstream response`, and one whose last attempt times out answers `-32007 Request timeout`. They used to answer `-32700 Invalid JSON-RPC response format`, the code for a malformed client request, and `-32000 Unknown error`.
- HTTP batch items and WebSocket requests have up to five seconds to finish recording abandonment and release resources after the client disconnects. Only an owner stuck past the shutdown bound is killed without a terminal event.
- Local head protection can recover after a rollback or an incorrectly high upstream head. It still retries stale lower heads.
- A height returned by `eth_blockNumber` is available to missing-block recovery before the client receives it, so a follow-up block read can retry the route that reported the height even while head projection is delayed.
- An HTTP batch item now gets the upstream answer if it arrived in time, even when Lasso's processing finishes after the deadline. The batch could previously return `owner_unresponsive` and lose the answer.
- When one HTTP batch item's processing exits abnormally, that item now returns its own `-32000` error with `data.reason` `owner_down`, and the other items keep their answers. The whole batch previously failed with HTTP 500.
- Local block continuity limits a head against a qualified reference that is still fresh when the answer arrives. A head above the limit needs a fresh observation from another upstream. Three independent upstreams with agreeing recent cadence measurements can widen the response band. When blocks arrive in a burst, the first unsupported answer is refused and subsequent corroborated answers can be served. An above-bound refusal reports the reference credit used in the decision. See [block regression protection](docs/BLOCK_CONTINUITY.md).

## [0.13.0] - 2026-12-04

### Changed

- A request that operator-declared capabilities rule out on every candidate is now refused by Lasso itself, before admission and before any `request_budget` token is spent, and the error names the declared fact. A log range above every `max_block_range` returns `-32005` with `data.reason: "log_range_too_large"` and the largest declared cap in `data.max_block_range`; a block older than every `max_block_age` returns `data.reason: "archive_required"` with the largest declared age in `data.max_block_age`; a method every provider declares unsupported returns `-32601`. Before, Lasso sent such a request to the refusing providers anyway: a range read spent a budget token and failed upstream, or answered "budget exhausted" with a retry that could never succeed, and an unsupported method reached every provider before failing. A wrong declaration now refuses requests the provider could serve, so check `unsupported_methods`, `unsupported_categories`, `max_block_range` and `max_block_age` and correct any that understate a provider. Probe-observed and learned refusals and limits never refuse a request this way and keep their last resort, and a provider with no declaration against the request that is passed over for an open circuit breaker or an empty budget keeps the ordinary, retryable error. The decision runs before selection, so it also holds when every circuit is open, and a direct pin is refused the same way against its provider's declarations. A pin that allows failover goes on to the other providers instead of sending its own provider a request its declarations refuse. See [declared capabilities](docs/ROUTING.md#declared-capabilities).
- Chain-identity probes skip an upstream that no profile references. An upstream is briefly in that state while a profile is published or retired, and it could take a probe then.
- A provider with `role: reserved` gets no head polls, chain-identity probes or `newHeads` observation unless its own entry asks, the rule a provider with a budget below one request per second already follows, and the same entry settings bring that work back. A reserved provider serves only the routes that name it, so idle observation was most of its other traffic: in an 8 s idle run at `chain_identity_interval_ms: 5000`, it received three `eth_chainId` probes. HTTP head polls still reach it only when an `eth_blockNumber` route names it. See [routes and reserved providers](docs/CONFIGURATION.md#routes-and-reserved-providers).
- The request path runs on a pure core: routing decisions are plain functions over data, and the server around them performs their effects (sends, timers, metrics, replies). Clients, upstreams and operators see the same behaviour as v0.12.0 except in three places. An upstream answer that arrived within the request deadline is now served even when Lasso's own work after it runs past the deadline; before, with `head_policy` set or when a `null` block read went to a second provider, that answer could be replaced by `-32000 Request deadline exhausted`, or the first provider's `null` returned in place of the second provider's block. An upstream error that negates quota wording with a curly apostrophe, such as `limit isn’t exceeded`, no longer marks the upstream as out of quota, as the straight apostrophe already did not. Lasso classifies the first 4,096 bytes of an upstream error message where it read the first 4,096 characters, so only an error longer than 4,096 bytes whose deciding phrase lies past that point in multi-byte text is read differently, and the message fingerprint in classification telemetry can change for such messages. The cost is about 3% more work per request: whole-VM reductions per request rose 2.8% on reads and 3.1% on failover, measured against loopback upstreams.

### Fixed

- Every entry of a JSON-RPC batch now reports its own route evidence. With `include_meta=body`, each routed entry carries its own `lasso_meta`, where a batch used to carry none. With `include_meta=headers`, `X-Lasso-Meta` holds a JSON array with one item per response entry, in response order, where it used to describe only the first entry, and `X-Lasso-Request-ID` lists each routed entry's request ID. The array falls under the existing `max_meta_header_bytes` limit, which a batch of three or more entries usually exceeds; Lasso then omits `X-Lasso-Meta` and keeps the request IDs, so body mode is the way to see route evidence for larger batches. See [response metadata](docs/OBSERVABILITY.md#response-metadata).
- An upstream that stays silent through an attempt's window always ends as a timeout at the attempt deadline. Before, the ending depended on which of two timers was handled first, so the same silence could answer differently from run to run. A replay-safe read whose last allowed send goes silent now answers `-32007 Request timeout`, where it usually answered `-32000 Unknown error`. A silent `eth_sendRawTransaction` answers `-32007 Request timeout`, with data saying the same signed transaction is safe to resend, and a silent `eth_sendRawTransactionSync` answers `-32000 Upstream dispatch outcome is indeterminate`. The silent provider's evidence is always a timeout at the deadline.
- An `eth_getLogs` read whose range ends in a tag such as `finalized` or `safe`, or runs backwards, and a read whose upstream declares a `request_budget`, no longer hold a stale upstream's hedge window while they are answered. Before, the next read that could take the hedge found the window held and sent none, so a recovered upstream could miss its measurement. See [stale-route hedge](docs/ROUTING.md#stale-route-hedge).
- An HTTP client adapter configured in place of the default one, which does not mark its own sends, now has each send marked started before Lasso hands it over. A signed once-only request whose attempt is cut off at its deadline counts as possibly sent and ends `-32000 Upstream dispatch outcome is indeterminate` after one submission. Before, the cutoff counted as unsent and the request could fail over and reach a second upstream. The default adapter is unchanged.

### Security

- Profile YAML is parsed with yaml_elixir 2.13.0, which fixes EEF-CVE-2026-140436: a profile whose YAML expands aliases exponentially could exhaust the node's memory at boot or on reload.

### Compatibility

- No configuration or storage format changes are required. A container deployment upgrades from v0.12.0 with the new image alone.
- A declaration that understates a provider now refuses requests Lasso used to send it. Check `unsupported_methods`, `unsupported_categories`, `max_block_range` and `max_block_age` before upgrading.
- For a batch with `include_meta=headers`, `X-Lasso-Meta` is a JSON array instead of one object, and is omitted when the array exceeds `max_meta_header_bytes`.
- Expect traffic and answers to move: requests that every declaration refuses get a local error and reach no upstream, reserved providers get no idle observation traffic unless their entry asks, a silent last send of a replay-safe read answers `-32007`, and each request costs about 3% more work.

### Known issues

- A provider a few blocks behind can still go first for a fixed block it hasn't reached. Its empty log list reaches the client, and so does its `null` when the client learned that block somewhere other than Lasso's `eth_blockNumber` ([#460](https://github.com/jaxernst/lasso-rpc/issues/460)).
- A `header not found` answer fails over to the next provider but doesn't get the extra send to a provider known to have the block. When that provider is half-open, the read can fail without trying it ([#458](https://github.com/jaxernst/lasso-rpc/issues/458)).
- A route that answers `eth_blockNumber` far above the chain can win missing-block recovery's one extra send over an honest route that reported the block, so the read returns `null` ([#465](https://github.com/jaxernst/lasso-rpc/issues/465)).
- With an even number of upstreams in a head round, a lagging one can become the mark ([#451](https://github.com/jaxernst/lasso-rpc/issues/451)).
- A pooled HTTP connection can be reused just after the upstream's keep-alive closed it, failing that attempt over ([#450](https://github.com/jaxernst/lasso-rpc/issues/450)).
- The `retry_after_ms` hint on a send that reached no upstream can cover only some of the providers it could have gone to ([#446](https://github.com/jaxernst/lasso-rpc/issues/446)).
- Head polls, probes and hedges hold the node's upstream admission slots as client requests do. At the node's admission limit, a client read to a healthy upstream can be refused with `admission_unavailable` while system work to a hung upstream waits out its timeout ([#481](https://github.com/jaxernst/lasso-rpc/issues/481)).

## [0.12.0] - 2026-11-30

### Added

- A chain's `routes` choose who serves one kind of request, and a provider's `role: reserved` takes it out of the general pool so it serves only the routes that name it. A route is keyed by a JSON-RPC method name or by `sends`, which covers every request carrying a signed transaction, and a method's own route beats `sends`. `only` keeps the request on the listed providers, in the order written; `prefer` tries them first and then the general pool. Each request is narrowed once, before selection, so pins, retries, failover, the stale-route hedge, a learned refuser's last-resort reach, hash lookups and subscription backfill all stay inside the providers its route allows. Every entry of a JSON-RPC batch takes its own route. After a reload changes the `eth_subscribe` route, a subscription pinned to a provider the route no longer allows stops at once. An unpinned one keeps its current source until a source the route allows can take it, so delivery isn't interrupted, and a provider the reload excluded or reserved keeps serving that stream only while no allowed source is connected. Backfill reads its source's head height from the source itself, so a reserved archive needs no `eth_blockNumber` route. For example, `routes: {eth_getLogs: {only: [archive]}}` sends log reads only to the provider that keeps history. Opt-in `lasso_meta` reports `route: {key, mode, providers}` on routed responses, and send-class error data carries the same object. A pin outside an `only` route is refused with `pin_outside_route`, and a pin to a reserved provider the route does not name with `provider_reserved`. A load or reload fails, naming the field, when a route names a provider the chain does not have or one whose declared capabilities refuse the route, when a reserved provider has no route, or when a route key is unknown. The refusal covers the whole load: at startup a misspelled provider ID in one route stops every profile from loading, valid ones included, and Lasso does not start, while an invalid hot reload keeps the current configuration serving. `Lasso.Providers.add_provider` and `update_provider` refuse `role` and any change the chain's routes contradict, and `ConfigStore.register_chain_runtime/3` takes a chain's `routes` and its providers' `role` as a profile file writes them, under the same checks as a file, and `ConfigStore.update_profile/1` and `inject_profile/1` refuse built routing whose route keys, modes, provider lists or reservations a file could not have written. The send and bundle methods (`eth_sendRawTransactionSync`, `eth_sendRawTransactionConditional`, `eth_sendPrivateRawTransaction`, `eth_sendPrivateTransaction`, `eth_cancelPrivateTransaction`, `eth_sendBundle`, `mev_sendBundle`, `eth_cancelBundle`, `eth_callBundle` and `mev_simBundle`) now belong to the `mempool` category beside `eth_sendRawTransaction`, so a provider declaring `unsupported_categories: [mempool]` is never sent them, and their latency is measured with the transaction family. See [routes and reserved providers](docs/CONFIGURATION.md#routes-and-reserved-providers) and [routing](docs/ROUTING.md#routes).
- A provider `request_budget` can declare a quota below one request per second. `requests_per_second` accepts any number from 1/86400 (one request a day) to 1000000, such as `0.0833` for a plan that allows five requests a minute; integers keep working as before. `burst` is an integer from 1 to 1000000 and defaults to the rate rounded up, so `0.0833` gets a burst of 1. Tokens refill continuously and a request needs one whole token: with `0.0833` and a burst of 1, one request is admitted, the next is refused with `retry_after_ms` near 12000, and the next admission arrives about 12 s later. A provider whose own budget is below one request per second gets no periodic head polls, chain-identity probes or `newHeads` observation by default, since a head poll every 12 s alone would spend a five-a-minute budget and leave client requests refused. `background_observations: true` on the provider entry brings all of it back; a head interval or `subscribe_new_heads: true` there brings back head work only, and an identity interval there brings back identity probes only. Without head polls such a provider keeps its priority position while it lags, so its empty `eth_getLogs` answer for a range ending within the agreement band of a current provider's head gets one extra send to that provider; an empty answer for an older range stands. A routed request that times out still schedules one probe, which draws on the budget. Another profile's reference to the same upstream that declares no budget keeps observing and spends the shared bucket. See [small request budgets](docs/CONFIGURATION.md#small-request-budgets). A value outside these bounds fails the load or reload with an error naming the field, where a `burst` above 1000000 used to be accepted. Writing an unchanged rate as `5.0` instead of `5` keeps the spent bucket on reload. See [outbound request budget](docs/CONFIGURATION.md#outbound-request-budget).

### Changed

- Fastest and balanced-fast rank on each upstream's mean latency with timeouts counted at the time they took, so an upstream that answers quickly but sometimes hangs until the attempt times out now ranks behind a slower one that always answers. Errors that return without a timeout and rate limits leave the mean alone, so failing fast cannot lower it. In the trial kit's partial-degradation scenario, where the 20 ms upstream holds one read in ten, reads sent to a hang fell from 1.2 to 9.2% to 0 to 0.9%.
- An upstream without current latency evidence is now measured by a hedge instead of by a client read. Fastest and balanced-fast rank it after every measured upstream, and when a replay-safe client read goes to a measured one, Lasso may send a copy of the read to such an upstream of the same profile as a system request. The client read is ranked and served exactly as before, and the hedge's answer is never returned to it. The hedge's outcome becomes the upstream's system evidence for the read's family, which ranks client reads until client evidence replaces it, so an upstream that recovers earns its traffic back. Each upstream takes at most one hedge per family and transport per five-minute evidence lifetime on a node. Hedges skip trace and debug methods, logs reads outside a known span, upstreams with current failure evidence and providers with a declared `request_budget`. They are not counted as client usage, and `Lasso.Diagnostics.hedges/2` reports them per upstream. A failing route's evidence again expires after five minutes instead of up to an hour, since a hedge, not a client read, measures it next. A hedge that admission refuses before it is sent leaves the window to the next read, and starting a hedge never waits on another process, so it cannot delay the client's answer. Before, an unproven upstream went first on about one read in nine and could spend that read's time on a hang.

### Removed

- **Breaking:** the chain `transactions` block and its `send_policy` metadata are gone, and a profile that still writes `transactions` fails to load with an error naming the replacement. Write `routes: {sends: {only: [relay]}}` and `role: reserved` on each listed provider; `fallback: read_providers` becomes `prefer` in place of `only`. Responses report `route` instead of `send_policy`, and the pin reasons `pin_outside_transaction_providers` and `transaction_provider_send_only` become `pin_outside_route` and `provider_reserved`.

### Fixed

- Runtime provider registration returns `{:error, {:invalid_profile_config, path, reason}}` for a provider with a key that is neither an atom nor a string, a non-string `id`, or a malformed `request_budget`, through `ConfigStore.register_chain_runtime/3`, `Lasso.Providers.add_provider/4` and `update_provider/5`. `register_chain_runtime/3` also returns it for a provider entry that is not a mapping. Before, several of these inputs raised inside the configuration store, and a few such calls in a row could stop the node's endpoint.

### Compatibility

- **Breaking:** a profile that writes a chain `transactions` block fails to load. Rewrite it as a `sends` route with `role: reserved` on each listed provider, as described under Removed. Responses report `route` instead of `send_policy`, and two pin reasons are renamed.
- A `request_budget` outside its bounds fails the load or reload, where a `burst` above 1000000 used to be accepted. A provider whose own budget is below one request per second gets no periodic head polls, identity probes or `newHeads` observation unless its entry asks for them.
- No storage format changes are required. A container deployment that writes no `transactions` block upgrades from v0.11.0 with the new image alone.
- Expect traffic to move: fastest and balanced-fast rank on mean latency with timeouts counted, an upstream without current latency evidence is measured by a hedge instead of a client read, and the send and bundle methods join the `mempool` category.

### Known issues

- A provider a few blocks behind can still go first for a fixed block it hasn't reached. Its empty log list reaches the client, and so does its `null` when the client learned that block somewhere other than Lasso's `eth_blockNumber` ([#460](https://github.com/jaxernst/lasso-rpc/issues/460)).
- A `header not found` answer fails over to the next provider but doesn't get the extra send to a provider known to have the block. When that provider is half-open, the read can fail without trying it ([#458](https://github.com/jaxernst/lasso-rpc/issues/458)).
- A route that answers `eth_blockNumber` far above the chain can win missing-block recovery's one extra send over an honest route that reported the block, so the read returns `null` ([#465](https://github.com/jaxernst/lasso-rpc/issues/465)).
- With an even number of upstreams in a head round, a lagging one can become the mark ([#451](https://github.com/jaxernst/lasso-rpc/issues/451)).
- A pooled HTTP connection can be reused just after the upstream's keep-alive closed it, failing that attempt over ([#450](https://github.com/jaxernst/lasso-rpc/issues/450)).
- The `retry_after_ms` hint on a send that reached no upstream can cover only some of the providers it could have gone to ([#446](https://github.com/jaxernst/lasso-rpc/issues/446)).

## [0.11.0] - 2026-11-28

### Changed

- A read of past state behind full nodes that keep only recent state now reaches an archive. A pruned-state refusal (such as geth's `missing trie node`) to a replay-safe state, proof or trace read below the accepted head no longer spends one of the read's dispatches; the walk stays bounded by the admission cap and the request deadline. Block, receipt and log reads, and reads at the head, still spend it.
- Learned historical depth applies per resource class instead of per method, so a cutoff learned from `eth_getBalance` refusals also covers `eth_call`, `eth_getCode` and `eth_getStorageAt` of the same state. `eth_getBalance` joins the `state` class, `eth_feeHistory` counts as a block read, and a read that names its block by hash takes its method's class. In the trial kit's pruned-history scenario (L1), refusals fell from 20 to 25 per run to 10 to 16.
- A route held back by a learned method refusal is now a last resort for the rest of the request instead of being dropped after the first dispatch. It is tried only after every ordinary candidate has been tried and while dispatch budget remains, so a read whose other routes fail no longer errors with budget unspent. Custom strategies' candidate lists keep such a route as their last entry too. A learned method refusal is withdrawn once accepted successes from its route make up more than a fifth of its recent outcomes, and otherwise lapses an hour after the refusals behind it. Routes deferred by a learned span limit or historical depth already wait behind the ordinary routes of their availability tier.

### Fixed

- A request over WebSocket now gets its method's own deadline, as it does over HTTP. Every WebSocket request used a fixed 10 s, so a method with a longer budget, such as `debug_traceTransaction` at 30 s, was cut off at 10 s, and one with a shorter budget, such as `eth_getBalance` at 2 s, waited the full 10 s on a stuck upstream before the client got a timeout. Methods without their own budget, subscriptions included, keep 10 s.
- The WebSocket failover docs now state bounded duplicate suppression, that a log whose block rejoins the canonical chain is delivered again, that a log from below the last delivered block can arrive after it, and that a removal announced only by a replacement that fails mid-recovery can be lost. Subscription behavior did not change.
- A `newHeads` or `logs` subscription that fails over to an upstream a few blocks behind the head it already delivered no longer closes with `1011` within milliseconds. After a `logs` replacement confirms its subscription, Lasso reads that upstream's head over its WebSocket; the replacement delivers every block above it, so that head, or the delivered head if higher, is a fixed boundary where replay ends. A `newHeads` replay ends at the HTTP head, and the heads the replacement holds above it link to it or are replayed by number. Lasso waits for HTTP to reach the boundary, checks the delivered block's hash against the one the client received, replays through the boundary, and then merges the events the replacement sent meanwhile, so heads arrive contiguous with no duplicate or gap. A replacement that never catches up still closes the subscription at the recovery deadline, as does a `logs` replacement whose HTTP never reaches its socket head, which `[:lasso, :subs, :failover, :degraded]` reports with reason `boundary_unreached`; and one on another branch at that height is replayed as a reorg. Replay also reaches the highest block of the events a failed replacement attempt dropped. Heads the replacement skips during recovery are replayed by number from HTTP without spending a recovery attempt, and a held head on another branch, including one at a height already merged, starts a repair that spends one. A reorg the stream's own upstream reveals with a log merges that log after the repair's replay, also when recovery moves to another provider. A `logs` stream that has delivered no log replays from the first head HTTP reports during recovery, within the replay window below the boundary. A replay range the upstream refuses as too wide, including with plan wording, is fetched in halves that together stay within one response's size cap, again in full if the chain reorgs between them, and again once HTTP reaches the boundary if its last block goes missing; every half stays charged to upstream response admission until replay hands it off. Each `logs` replacement adds one `eth_blockNumber` request over its WebSocket, bounded by that method's deadline; when it gives no head, replay ends at the HTTP source's head, and runs once more through the block of the highest held log above that head. See [WebSocket configuration](docs/CONFIGURATION.md#websocket). Fixes #467.
- A client that reads `eth_blockNumber` through Lasso and then reads that block no longer gets `null` from a lagging upstream that went first. Every head advance Lasso serves to a client in an `eth_blockNumber` answer now counts as that upstream's report, where it used to be sampled at most once per upstream every 250 ms, so the null fails over to the upstream that served the head. Part of #460.

### Compatibility

- Learned outcome statistics move to version 3. Version-2 rows load unchanged, except rows for the retired `balance` class, which are dropped and relearned.
- Learned historical depth moves to version 4. Version-2 and version-3 rows are dropped and relearned.
- No configuration changes are required. A container deployment upgrades from v0.10.0 with the new image alone.
- Expect traffic to move: a state read below the head can reach an archive after several pruned-state refusals, a route held back by a learned method refusal is tried last instead of skipped, and WebSocket requests time out at their method's deadline.

### Known issues

- A provider a few blocks behind can still go first for a fixed block it hasn't reached. Its empty log list reaches the client, and so does its `null` when the client learned that block somewhere other than Lasso's `eth_blockNumber` ([#460](https://github.com/jaxernst/lasso-rpc/issues/460)).
- A `header not found` answer fails over to the next provider but doesn't get the extra send to a provider known to have the block. When that provider is half-open, the read can fail without trying it ([#458](https://github.com/jaxernst/lasso-rpc/issues/458)).
- A route that answers `eth_blockNumber` far above the chain can win missing-block recovery's one extra send over an honest route that reported the block, so the read returns `null` ([#465](https://github.com/jaxernst/lasso-rpc/issues/465)).
- With an even number of upstreams in a head round, a lagging one can become the mark ([#451](https://github.com/jaxernst/lasso-rpc/issues/451)).
- A pooled HTTP connection can be reused just after the upstream's keep-alive closed it, failing that attempt over ([#450](https://github.com/jaxernst/lasso-rpc/issues/450)).
- With a transaction fallback to read providers, the `retry_after_ms` hint on a send that reached no upstream covers only the read providers ([#446](https://github.com/jaxernst/lasso-rpc/issues/446)).

## [0.10.0] - 2026-11-27

### Added

- BNB Smart Chain (`/rpc/bsc`) and Tempo (`/rpc/tempo`) in the bundled public profile, from keyless endpoints that passed two qualification passes. Evidence is in `docs/evidence/public-template/56.md` and `4217.md`.

### Changed

- Routes that name no strategy, such as `/rpc/:chain`, `/rpc/profile/:profile/:chain` and their WebSocket equivalents, now use `balanced-fast`, which spreads load while favoring the quickest providers. `load-balanced` stays available by name. To keep the old default, set `config :lasso, :provider_selection_strategy, :load_balanced`.
- A chain whose profile sets no head-poll interval now polls heads every `max(2 * block_time_ms, 5000)` ms, or 12 s without `block_time_ms`, instead of a fixed 12 s. Periodic `eth_chainId` identity checks run every 30 minutes instead of on every head poll. A routed request that times out still schedules a probe of its upstream, so a hung upstream still leaves rotation. Set `monitoring.chain_identity_interval_ms` to keep a shorter identity interval.
- `fastest` now ranks every request with the weighted latency permutation that `balanced-fast` uses, at exponent 8 instead of 3. A route half as fast as the quickest goes first about 1 time in 257; one ten times slower, about once in 10^8. One unproven route per request, with no evidence or only stale evidence, competes at 1/8 of the quickest route's weight, so a route that slows down or a new provider is measured again instead of being held off by a cached winner. Unproven routes in `balanced-fast` include stale ones too.
- A registered transaction send, such as `eth_sendRawTransaction`, reaches up to three providers one at a time with or without a chain `transactions` block. `eth_sendRawTransaction` fails over on every rejection except known transactions and sender faults, which it also reads from a plaintext non-2xx body, and a rate-limit or quota refusal or a `-32601` does not count toward the three. Before returning a rejection, Lasso looks up the hash on the upstream that answered last and on each earlier one that may have broadcast it, and returns the hash when one finds it, or `-32000` "Upstream dispatch outcome is indeterminate" when an earlier send may have broadcast and a lookup could not answer. See [transaction sends](docs/RPC_STANDARDS.md#transaction-sends).
- Reads that need the latest block are judged by head rounds. Each round asks every upstream on the chain for its head at the same moment, and an upstream's lag is the round's highest agreeing height less its own, credited for the blocks the configured block time fits between its answer and the highest one. A route whose lag is above the agreement band is tried after the others until a later round measures it within the band. An upstream that answers first every round while behind keeps its lag, where before a steadily lagging upstream could look current once its observation aged against a newer one. On a local benchmark with blocks alternating between 250 ms and 2 s, reads served more than a block behind fell from 3 to 15% to 0.4% or less. A `head_suitability` decision in `lasso_meta` lists each deferred or unmeasured route with `lag` and `lag_age_ms`, and no longer carries `mark`, `outlier` or `omitted_outliers`. Reads at a fixed block keep their current judgment. See [Head freshness](docs/ROUTING.md#head-freshness).
- `load-balanced` gives fewer first picks to a route that fails clearly more often than its peers. Each route keeps a recent failure rate per method family; one above both twice the peers' lower median and 1/32 is weighed down by the square of that ratio, never below 1/8 of a peer's share, and returns to an equal share as its rate decays. A rate limit doesn't count, and when every route fails alike none is deferred. With one of three upstreams holding every tenth read until it timed out, reads sent to it fell from about 3% to under 2% and p99 from about 3.1 s to 1.3 s. Set `LASSO_PROVIDER_KNOWLEDGE_FAILURE_RATE_DEFERRAL_MODE=off` to share load equally. See [Load Balanced](docs/ROUTING.md#load-balanced).
- A failing route's evidence lifetime doubles with each consecutive failure after the first, up to an hour, so a route that never answers is re-sampled a few times a day instead of every five minutes. A success resets it.

### Removed

- Bounded read exploration and its `config :lasso, :routing_exploration` settings. Both adaptive strategies now sample unproven routes in their ranking. The `exploration` attempt kind is gone from execution facts, whose version-2 wire shape is otherwise unchanged.
- The response-latency learner and its `response_latency` provider-knowledge effect mode. The mode reordered `fastest` results and has nothing to reorder now that `fastest` samples routes itself.

### Fixed

- An identity probe whose answer is empty, unparsable, null or not a valid hex chain ID no longer marks the upstream as serving the wrong chain. Only a readable wrong chain ID does. Previously one malformed answer blocked HTTP requests to that upstream until the next identity check; it now counts as an ordinary probe failure and requests keep flowing.

- A background HTTP 429 holds an upstream out of routing only for its `Retry-After`, or 30 s without one. The identity prober recorded a fixed 60 s cooldown on every 429, and the head poller held the route for at least two poll intervals, so a provider that asked for one second could stay out for a minute. A head-poll answer that names exhausted quota still holds the upstream for at least an hour, and a rate-limited probe no longer counts as unhealthy.
- Learned feedback reaches the learner from every bucket of its delivery lane. Only the lowest-numbered bucket with queued work was drained, so feedback in the others, such as a method refusal, waited until it expired and the matching limit was learned late or not at all. With a lower bucket kept busy, a higher bucket's item now arrives in milliseconds where before it was never delivered.

### Security

- db_connection 2.10.3, for EEF-CVE-2026-133555.

### Compatibility

- No storage format or configuration changes are required. A container deployment upgrades from v0.9.0 with the new image alone.
- Expect traffic to move: requests that name no strategy route with `balanced-fast`, `fastest` samples slower routes now and then, `load-balanced` sends fewer first picks to a route that fails often, and a raw transaction send can reach up to three providers.
- Removed settings (`config :lasso, :routing_exploration` and the `response_latency` effect mode) are no longer read.

### Known issues

- Between head observations, a provider a few blocks behind can still answer a read at a fixed block it hasn't reached with `null` or an empty log list ([#460](https://github.com/jaxernst/lasso-rpc/issues/460)).
- A `header not found` answer fails over to the next provider but doesn't get the extra send to a provider known to have the block. When that provider is half-open, the read can fail without trying it ([#458](https://github.com/jaxernst/lasso-rpc/issues/458)).
- With an even number of upstreams in a head round, a lagging one can become the mark ([#451](https://github.com/jaxernst/lasso-rpc/issues/451)).
- A pooled HTTP connection can be reused just after the upstream's keep-alive closed it, failing that attempt over ([#450](https://github.com/jaxernst/lasso-rpc/issues/450)).

## [0.9.0] - 2026-11-21

### Added

- Standalone archives for Linux x86_64, Linux aarch64 and macOS on Apple silicon, attached to each release. They run without Erlang, Docker or system OpenSSL and start with no environment variables: unpack one and run `lasso/bin/lasso start`. They need glibc 2.28 or later on Linux and macOS 12 or later. Each archive has a checksum, an SPDX SBOM and build provenance. See [Standalone Archives](docs/DEPLOYMENT.md#standalone-archives).
- `sidecar.vm.args` in the release, for a node that another application starts on the same machine: two schedulers that sleep as soon as they are idle. Use it with `RELEASE_MODE=interactive`. See [Running Beside Another Application](docs/DEPLOYMENT.md#running-beside-another-application).
- `scripts/measure_profile.mjs` sends the same calls, at the same moment, to each provider directly and through a Lasso profile that uses those providers, and prints answers, errors by kind, latency percentiles, the answering provider and upstream sends per call. It needs Node.js 18 or newer, no packages and a clone of this repository. See [Measure a profile against its own providers](docs/MIGRATION.md#measure-a-profile-against-its-own-providers).

### Fixed

- A request that reached a circuit breaker just as it changed state is no longer refused. A request reads the breaker's last published state, and if the breaker moved to half-open for a recovery attempt or closed before answering, it refused the request as unavailable although it would have admitted it. A WebSocket subscription recovering through its only HTTP upstream was closed with "continuity exhausted" on that one refusal, with most of its recovery time unused. The breaker now answers from its current state.
- A node no longer stops at boot when it cannot create its benchmark snapshot directory, as happened when a standalone archive was unpacked somewhere read-only. It starts, serves requests and logs that snapshots will not be saved. Set `RELEASE_TMP` or `LASSO_SNAPSHOTS_DIR` to a writable directory to keep them.
- `fastest` no longer keeps sending a method family to upstreams that are failing when none has qualified yet. With no qualified upstream it ordered candidates by prior latency and then provider id, so an upstream with three consecutive failures and no successes still sorted ahead of an untried one with a later id. With two of three upstreams accepting requests and never answering, 629 of 900 requests failed in a three-minute run, and every `eth_call` failed until the end; with this change 8 failed, all in the first three seconds. Upstreams whose evidence is unreliable now sort after the other unqualified ones. See [fastest](docs/ROUTING.md#fastest).
- `balanced-fast` no longer locks a method family onto the first upstream to qualify. It ranked qualified upstreams ahead of all others, so the first one to reach three successes in a family kept that family's traffic and the rest never earned the samples to qualify. On three healthy upstreams at 20, 60 and 120 ms, `eth_call` or `eth_getLogs` could stay on a slower one for a whole run. Reliable upstreams with latency evidence (client samples in the method family, else the same family's system prior) now share one weighted permutation, joined in each ranking by one upstream with no latency evidence at the weight of the quickest. Upstreams with three consecutive failures or a recent success probability below 0.75 follow, ordered the same way. `fastest` is unchanged. See [balanced fast](docs/ROUTING.md#balanced-fast).
- A provider steadily behind the freshest head no longer starts serving `latest` reads again between head polls. Each provider was credited with the blocks the chain could have produced since its own head was observed, while the freshest head was not credited the same way, so on a fast chain a provider polled at the same moment soon looked current. Requests that need the latest block now credit only the time between the two observations; reads at a fixed block keep crediting the observation's full age. See [Head freshness](docs/ROUTING.md#head-freshness).
- An upstream that accepts requests and never answers now leaves the route. Request timeouts never counted against a provider's circuit and nothing else checked it, so under `priority` every request first waited out its attempt on that upstream, and with two such upstreams ahead of a healthy one every `eth_getBalance` failed. A request timeout still does not count, because it shows only that the upstream was slower than that attempt's share of the request budget. It now has the health prober check the upstream on its next tick, and two consecutive probe timeouts (five seconds each) open its HTTP circuit. See [Circuit Breaker System](docs/ARCHITECTURE.md#circuit-breaker-system).

### Security

- Phoenix 1.8.17 and Phoenix.PubSub 2.4.1, for CVE-2026-128361 (an unsanitized presence key crashes the Presence tracker) and CVE-2026-129344 (a channel message that cannot be serialized crashes broadcast dispatch for clients on a shared topic).
- Phoenix LiveView 1.1.34, for CVE-2026-126334 (joining a LiveView without `"url"` skips its `live_session` `on_mount` hooks).

### Changed

- A release starts with no environment variables. Without `RELEASE_COOKIE` or `CLUSTER_DNS_QUERY` it runs without Erlang distribution, so it opens no EPMD or distribution port and never uses the cookie written into the release at build time, which every copy of the same build shares. Unless `LASSO_NODE_ID` and `SECRET_KEY_BASE` are set, such a node uses the node ID `local` and generates `SECRET_KEY_BASE` per boot (dashboard sessions end at restart). It reads the profiles the release now carries in `config/profiles` and writes benchmark snapshots under `RELEASE_TMP`. A distributed node still requires `SECRET_KEY_BASE` and `LASSO_NODE_ID`. See [Launching a Native Release](docs/DEPLOYMENT.md#launching-a-native-release).
- **Behavior change for native releases started without `RELEASE_COOKIE`**, as the deployment guide showed: such a node ran Erlang distribution with the build-time cookie and now runs without it, so `lasso reload`, `rpc`, `remote`, `stop`, `restart` and `pid` exit with a message that distribution is off. Set `RELEASE_COOKIE` when starting the node and when running these commands, or restart the node to apply profile changes; `lasso check-config` is unaffected. Container images, including the source `compose.yml` and `./run-docker.sh`, are built without the release's `env.sh` template and keep their current distribution behavior.
- `vm.args` no longer fixes the scheduler count to the cores of the machine that built the release; the VM uses the cores, and any CPU quota, of the machine it runs on. The flags that restated OTP 28 defaults (`-smp auto`, `+t 1048576`, `+P 1048576`, `net_ticktime 60` and `prevent_overlapping_partitions true`) are removed. Container images never used this file, so they are unaffected.
- Requests whose URL names no strategy (`/rpc/:chain`, `/rpc/profile/:profile/:chain`, `/ws/rpc/:chain` and `/ws/rpc/profile/:profile/:chain`) route with `balanced-fast` instead of `load-balanced`. This changes behaviour for those URLs: providers with lower recent latency receive more of the traffic, where `load-balanced` spread it evenly regardless of latency. URLs that name a strategy are unchanged. To keep the previous behaviour, route through `/rpc/load-balanced/:chain` (or `/rpc/profile/:profile/load-balanced/:chain` and the WebSocket equivalents), or set `config :lasso, :provider_selection_strategy, :load_balanced`. See [Default Strategy](docs/CONFIGURATION.md#default-strategy).
- Requests that need the chain's latest block prefer providers with a current head, under every strategy. A request's need comes from its own parameters: a `latest` selector, the upper bound of a log or trace range (an omitted one means `latest`), an omitted optional selector on reads such as `eth_call` and `eth_getBalance`, and lookups by transaction hash. A provider whose observed head is behind the profile's freshest head by more than the agreement band (about two seconds of blocks) is tried after the others, and so is one reporting the agreed head height on a different block hash. Historical reads at a fixed block, block-hash lookups, `finalized` and `safe` reads and writes keep strategy order, so a provider a few blocks behind still serves the blocks it has. No provider is excluded: when the current ones fail, a lagging one still answers. Head reads routed through Lasso count as observations, so this works with background polling off. See [Head freshness](docs/ROUTING.md#head-freshness).

### Removed

- `selection.max_lag_blocks` is retired. A fixed block count means different things on different chains (ten blocks is 2.5 seconds at 250 ms blocks and two minutes at 12-second blocks), and the filter excluded lagging providers even from historical reads they could serve. Profiles that still set it keep loading; the field has no effect, and each load logs a warning naming the profile and chains. Remove it from your profiles. Nothing replaces it: freshness preference is automatic and follows `block_time_ms`.

### Compatibility

- No storage format changes. A container deployment, including the downloadable `compose.yml`, upgrades from v0.8.6 with the new image alone and keeps its distribution behavior and data paths.
- A native release started without `RELEASE_COOKIE` runs without Erlang distribution. Set `RELEASE_COOKIE` when starting the node and when running `lasso reload`, `rpc`, `remote`, `stop`, `restart` or `pid`; without it those commands exit with a message that distribution is off, and SIGTERM stops the node.
- A native release started without `LASSO_DATA_DIR` or `LASSO_PROFILES_DIR` reads the profiles it carries and writes snapshots under `RELEASE_TMP`, no longer `config/profiles` and `priv/benchmark_snapshots` in its working directory. Set `LASSO_DATA_DIR` to keep your own profiles and history. Its scheduler count now follows the machine it runs on, not the build machine.
- Profiles that set `selection.max_lag_blocks` still load and log a warning on each load. Remove the field.
- Expect traffic to move: requests for the latest block try providers more than the agreement band behind the freshest head after the others, `balanced-fast` spreads each method family across reliable upstreams, and an upstream whose health probe times out twice in a row has its HTTP circuit opened.

## [0.8.6] - 2026-11-19

### Added

- `lasso check-config` and the profile loader warn about each `*.yaml` file in the profiles directory. Profile files must end in `.yml`; previously a `.yaml` file was skipped without a word, so its profile returned 404 while `check-config` reported the configuration valid. The warning never fails a check, load or reload, and files starting with `.` or `_` stay silent.
- The README and `docs/DEPLOYMENT.md` show how to run a profile exported from a hosted Lasso account on a self-hosted node.

### Fixed

- A WebSocket continuity backfill that fails on one HTTP source and is retried on another is now logged once, at warning level, instead of several times at error level. Owner crashes, an expired recovery deadline and terminal resubscribe failures still log at error.
- An upstream that answers HTTP 402 because its plan allowance is spent is treated like HTTP 429: Lasso tries the next provider, keeps any `Retry-After` hint as that provider's cooldown, and no longer counts the refusal toward the provider's circuit breaker. Previously each 402 counted as a provider failure, so a keyed upstream whose daily allowance ran out could open its circuit for every method. When every provider refuses, the client gets `-32005` with no upstream body bytes.
- A gateway that refuses a method with HTTP 406 and a non-JSON-RPC body (RFC 9110 15.5.7, before its RPC handler runs) no longer counts as a provider failure. Lasso tries the next provider for that request and leaves the refusing provider's circuit closed, so its other methods keep serving. Previously five refusals of one method opened the circuit for every method. When no provider serves the request, the client gets a `-32006` capability refusal with no upstream body bytes. Previously a 406 body that was not valid UTF-8 made the client response fail with HTTP 500.

### Changed

- The bundled `public` profile serves Robinhood Chain (chain ID 4663), and its Base providers are the keyless endpoints that passed two live qualification passes. Each provider declares the log range and request budget it sustained, providers that refused log queries are kept out of `eth_getLogs`, and only endpoints that served account state at genesis in both passes take historical reads. Base no longer lists endpoints that failed qualification or that their operator documents as not for production. See the [qualification evidence](docs/evidence/public-template/).
- The bundled `public` profile serves Optimism (chain ID 10), Unichain (130) and World Chain (480) from keyless endpoints that passed two live qualification passes, with the same per-provider log ranges, request budgets and history rules as Base. Each chain keeps an archival provider with no declared log range for historical `eth_getLogs`. World Chain has two primary keyless routes.

### Removed

- `LASSO_COWBOY_TELEMETRY_ENABLED` is gone. Cowboy per-request telemetry was already on by default and now always is; setting the variable has no effect.
- The unused provider-knowledge template shadow path is gone: the `:provider_knowledge_template_observer`, `:provider_knowledge_template_outcomes`, `:provider_knowledge_template_catalog`, `:provider_knowledge_classifier_mode`, `:provider_knowledge_request_fault_mode` and `:provider_knowledge_eval_sample_enabled` application settings, the `[:lasso, :provider_knowledge, :classifier_shadow]` telemetry event, the `classifier_shadow_since_boot` census field, and the `:provider_messages` and `:provider_outcomes` projection lanes. All were off or inert in Core, so routing is unchanged; setting any of these settings now has no effect.

### Compatibility

- No storage or profile format changes. Upgrading from v0.8.5 needs only the new image or release.
- HTTP 402 and 406 refusals no longer open circuits. They appear as rate limits and capability refusals, so alerts keyed on those circuit openings stop firing.
- Setting a removed variable or application setting has no effect and is not an error.

## [0.8.5] - 2026-11-19

### Added

- A provider can declare `request_budget` (`requests_per_second` and an optional `burst`) to cap what each Lasso node sends that upstream: client requests, retries and fallbacks, subscription calls, and background head and identity checks. Every profile that references the same upstream shares one budget. When the budget is spent, requests move to another eligible provider without counting against the spent one, and background checks skip their turn. If every eligible provider is spent, the client gets `-32005` with `data.reason: "upstream_request_budget_exhausted"` and `data.retry_after_ms` set to the earliest refill. Provider details show the budget and admitted and refused totals. Previously a provider with a hard request quota needed a separate egress limiter in front of Lasso. See [outbound request budget](docs/CONFIGURATION.md#outbound-request-budget).

### Fixed

- Providers added or updated at runtime keep every setting a profile file accepts. Previously runtime registration copied a fixed list of fields and silently dropped the rest, such as `background_observations` and the observation intervals. Runtime changes now go through the same parser and schema as profile files, and the whole candidate configuration is validated before anything is published, so an invalid change returns an error and leaves the running configuration untouched.
- `Lasso.Providers.update_provider/4` keeps omitted settings, and an explicit `nil` removes an optional one. Two updates to the same provider at once can no longer overwrite each other: the second returns `{:error, :provider_changed}`.
- Providers with only a `ws_url` load and serve. Previously some startup and dashboard paths assumed an HTTP URL.
- After an HTTP connection failure, Lasso stops routing to the refused endpoint and restores it within seconds of recovery, including subscription replay while the circuit is on probation.
- When a disconnect cancels an in-flight replacement for a sole-provider WebSocket subscription, the subscription waits for reconnect within its recovery deadline instead of closing as though the provider had been removed.
- `eth_getLogs` refusals for exactly one block (equal resolved `fromBlock` and `toBlock`, or a `blockHash` query) no longer tell clients to narrow the range. Lasso tries other providers and, if none serves the request, returns a `-32006` capability refusal without narrowing advice, so missing history can't trap a client in repeated narrowing.
- Dashboard cluster coverage shows responding nodes out of expected nodes. Missing configured nodes stay in the total, and traffic summaries read as incomplete until every expected node reports. Without `:expected_cluster_nodes`, the total is the connected node count.

### Changed

- Capability and error-rule category names must be categories Lasso knows. Previously an unknown name loaded and never matched anything; now the profile fails to load with an error naming the field.

### Compatibility

- No storage changes. Upgrading from v0.8.4 needs only the new image or release.
- Profiles with unknown `capabilities.unsupported_categories` or `error_rules[].category` names must fix them before upgrading.
- `Lasso.Providers.update_provider` accepts only plain map patches; a struct returns `{:error, :invalid_provider_updates}`. Code that updates the same provider concurrently should retry on `{:error, :provider_changed}`. `add_provider` and `update_provider` reject fields a profile file would reject, including `credentials`, which was accepted at runtime and never used.

## [0.8.4] - 2026-11-18

### Fixed

- When one provider refuses an `eth_getLogs` range as too large and the remaining attempts time out or are rate-limited, the client receives the range error (`-32005`, `data.reason: "log_range_too_large"`, `data.action: "reduce_block_range"`) instead of whichever timeout or rate limit came last. Previously the advice could be lost, so a client kept retrying a range no provider would serve. When refusing providers set `capabilities.limits.max_block_range`, `data.max_block_range` reports the smallest of those caps. Lasso no longer reads a number from provider error text, which could report a history-retention limit as a range cap.
- HTTP 429 responses honor the wait the provider asks for. A `Retry-After` header, in seconds or as an HTTP date, takes precedence; otherwise Lasso uses `data.retry_after_ms`, then `data.retry_after` in whole seconds, then a delay in the message such as `Try again in 120 seconds`. Previously the header was ignored, so a provider that asked for two minutes got traffic back after the 30-second default. Every delay is capped at ten minutes, however large the value. Lasso keeps the 429's code and up to 1,000 bytes of its message and discards the rest of the error body.
- When the only upstream behind a subscription disconnects while Lasso replays missed blocks and returns within the 30-second recovery deadline, the subscription continues and delivers later heads. Previously the client was closed with `1011` even though the provider came back. Replay also tries an independent HTTP source before the replacement provider's own endpoint on chains with `transactions` routing, as it already did on every other chain.

### Changed

- A zero or past `Retry-After` value is ignored in favor of the body hint or the default cooldown, so it can't send traffic straight back to a provider that is refusing it.
- Startup and reload reject `capabilities.limits.block_age_methods` entries whose method has no block number parameter Lasso can read, such as `eth_getLogs`. The error says to remove the entry and to limit log queries with `max_block_range` instead. Such an entry used to load and never apply; now the profile fails to load.

### Documentation

- `fastest` measures latency per kind of request (basic reads, state, logs, trace, transactions, subscriptions) and transport, not per method. `round-robin` is an alias of `load-balanced`, which randomizes provider order per request, and responses report it as `load_balanced`.
- Profiles that reference the same upstream share its health and circuit breakers.

### Compatibility

- No storage changes. Upgrading from v0.8.3 needs only the new image or release.
- Profiles listing a method without a readable block number in `block_age_methods` must drop that entry before upgrading.

## [0.8.3] - 2026-11-18

### Fixed

- When a subscription moves to a replacement provider, that provider's first event reaches the client. Previously it could arrive before Lasso finished switching and be dropped, so the client skipped a head or the logs in it. Events from a replacement attempt that fails are now discarded before the next attempt, so a log that the winning provider's replay doesn't contain, such as one from a fork, no longer reaches the client.
- Subscription recovery replays through the highest block the stream already saw, including blocks seen only in events from a discarded replacement attempt. Previously recovery could complete below that height, so a `logs` subscription could skip a log and a `newHeads` subscription could miss the last head it saw until another one arrived. When the chosen replay source is behind, Lasso tries another eligible HTTP source that has caught up before waiting on the lagging one, which it re-checks every 100 ms. Every attempt shares the original 30-second recovery deadline. If no source covers the height in time, the client is closed with `1011` instead of skipping blocks.
- When an upstream WebSocket sends a ping and a close frame in one batch and then drops the connection, Lasso keeps the upstream's close code and reason, such as `1011`. Previously the failed pong write replaced them with a transport error.
- Provider configuration errors name the profile, chain and provider (by `id`, or by position when there is no `id`), the exact failing field, the expected type or allowed fields, and the type found. Previously an invalid provider reported a generic `invalid value type or range`, an unsupported field didn't list the supported ones, and a header error didn't say which field was wrong. Values, credentials and header names stay out of the message.
- Providers added at runtime are checked against the same `url`, `ws_url` and `priority` rules as profile files. Previously runtime registration with `validate: false` accepted a provider with no URL or a string priority.
- Subscription integration tests restore the suite's WebSocket client setting during teardown. Clearing it had crashed shared test runtimes, which made an exhausted subscription close after about one second in CI instead of after its 30-second recovery window.

### Compatibility

- Configuration errors keep the `{:invalid_profile_config, field, message}` shape, but `field` now starts with `profile.<name>.` and names the provider, and `message` states the expected and found types. Scripts that match the old message text need updating.
- Runtime provider registration reports header and field errors found during registration as `{:invalid_profile_config, field, message}` instead of `:invalid_provider_headers`.
- No storage changes. Upgrading from v0.8.2 needs only the new image or release.

## [0.8.2] - 2026-11-17

### Security

- Update Plug to 1.20.4 to address EEF-CVE-2026-120287, where the multipart `:length` limit did not count part and header framing.
- `mix hex.audit` still ignores EEF-CVE-2026-115701 (Cowboy) and EEF-CVE-2026-113431 (Cowlib) until a Hex release fixes them. Keep public nodes behind a reverse proxy that speaks HTTP/1.1 to Lasso; see [deployment](docs/DEPLOYMENT.md).

### Fixed

- An HTTP 429, 401 or 403 from an upstream now fails a read over to another provider even when its body is a JSON-RPC invalid-request or parse error. Previously Lasso could return it to the client as a bad request while a healthy provider went unused. Every HTTP 429 counts as a rate limit, and the body's quota wording and any retry-after hint stay with the error, so a quota refusal still keeps its longer cooldown.
- After a provider explicitly refuses a method, Lasso tries one route from an independent provider before more routes from the one that refused. Previously a read could spend its whole three-dispatch budget on routes from the refusing provider. Routes on unrecognized hosts are not treated as independent, and the next ordinary route stays within the budget.
- Subscriptions survive a brief upstream WebSocket disconnect. Recovery keeps retrying within its 30-second deadline, so a returning original provider or a sole upstream can resume the subscription; previously the client could be closed within milliseconds. Permanent failures and the deadline still close the client with `1011`.
- Refusing one incoming subscription frame under node-local ingress pressure now invalidates only that subscription, which recovers through the continuity path. Previously it closed the shared upstream WebSocket, failing unrelated pending requests and disconnecting every subscription on it.
- Lasso reads the `id`, `result` and `error` of a JSON-RPC response only at its top level. An upstream error whose `data` contained its own `id` could be matched to the wrong request.
- Provider URLs with credentials (`https://user:password@host/rpc`, `wss://user:password@host/ws`) authenticate with HTTP Basic on HTTP requests, WebSocket handshakes and discovery. Previously credentialed HTTP URLs failed and credentialed WebSocket URLs were rejected. Credentials no longer appear in discovery output or inspected state. See [configuration](docs/CONFIGURATION.md#environment-variable-substitution).
- `mix lasso.probe` works on a standalone node. It refused its own HTTP requests and reported zero supported methods.
- `/api/health` reports `cluster.enabled` from configured clustering (expected peers or libcluster topologies) or connected peers. A standalone node no longer reports clustering because a topology snapshot exists or Erlang distribution is on.
- The dashboard method row labels average latency `avg` instead of `p50`, and the browser no longer logs an unknown-hook error on every dashboard load.

### Changed

- Dashboard call counts, routing share, success rate, latency percentiles, RPS and per-method figures count client requests only. Lasso's own head polls, health probes and discovery no longer appear as provider traffic. Block height, lag and circuit state are unchanged.
- `deployment/compose.release.yml` in a source checkout defaults to the current release image instead of v0.4.5. The `compose.yml` attached to each release already named its own image.

### Added

- Container publication runs an upgrade check from the previous published release on both native architectures: it upgrades from that release's image, rolls back and recovers forward, and attaches the evidence to the release. A missing or unreadable previous-release record fails publication. See [releasing](docs/RELEASING.md#block-continuity-qualification).

### Documentation

- Migration describes transaction sends with transaction providers (up to three sends, one provider at a time, within the deadline) and points to `/rpc/priority/:chain`.
- Configuration states that unsupported methods fall back to the unsupported providers when no provider supports a method, that `max_block_age` has no effect on `eth_getLogs`, and how to run `check-config` and `reload` from source.
- Testing states that `--include integration` also runs tests that carry an excluded tag.
- The stale `.claude/` directory is removed.

### Compatibility

- One configuration change can be needed. A provider that puts credentials in its `url` or `ws_url` and also sets an Authorization header through `headers`, `auth_headers` or `api_key` now fails validation at startup or reload. Keep one of the two.
- Scripts that read `cluster.enabled` from `/api/health` on a standalone node with Erlang distribution on now see `false`.
- No storage changes. Upgrading from v0.8.1 needs only the new image or release.

## [0.8.1] - 2026-11-17

### Fixed

- A WebSocket subscription in a profile with exactly two providers now survives losing either one. Previously the subscription closed with `1011 Lasso subscription continuity exhausted`, because the blocks missed during failover could only be fetched from a third provider. Lasso now fills them from another eligible HTTP provider first and, when none is left, from the replacement provider's own HTTP endpoint.
- `head_policy: local` follows a same-height reorg. It could return the displaced latest block, and a canonical EIP-1898 state read that followed could fail.
- The dashboard reads each provider's height and lag from its own profile. With two profiles on one chain ID it could show a negative block height while reporting Healthy. The chain panel's recent decisions, distribution and RPS show live traffic again, and load-balanced mode is described as randomized order rather than even shares.
- `mix test` passes reliably on a fresh clone. Tests that relied on fixed sleeps now wait for the transitions they check. Two wall-clock measurements, the parser latency ceiling and the deadline-wakeup p95, moved under the excluded `:slow` tag; see [testing](docs/TESTING.md).

### Security

- `mix hex.audit` ignores EEF-CVE-2026-115701 (Cowboy) and EEF-CVE-2026-113431 (Cowlib) until a Hex release fixes them. Run public nodes behind a reverse proxy that speaks HTTP/1.1 to Lasso; see [deployment](docs/DEPLOYMENT.md).

### Removed

- The root `examples/` directory, including the executable logical-read client. [Read at one block](docs/READ_AT_ONE_BLOCK.md) remains the guide for hash-pinned reads.

### Documentation

- The architecture, deployment and contributing guides match the code: transaction sends are supported, `PHX_SERVER` is optional, and native releases have a launch example using `LASSO_DATA_DIR`.
- Configuration and routing state what transaction providers leave visible: simulations send calldata to read providers, hash polling links a connection to a transaction, and identity probes and head subscriptions still reach transaction providers.

### Compatibility

- No configuration or storage changes. Upgrading from v0.8.0 needs only the new image or release.

## [0.8.0] - 2026-11-04

### Added

- Choose which providers receive your signed transactions. A chain's `transactions: {providers: [provider_id], fallback: none}` block sends transactions only to those providers, and reads, subscriptions and block recovery use the others. Sending fails closed by default; `fallback: read_providers` adds an explicit second phase over the read providers. See [configuration](docs/CONFIGURATION.md#transaction-providers) and [routing](docs/ROUTING.md#transaction-providers).
- Opt-in metadata reports `send_policy` on sends, plus `execution_safety` and `classified_by` on every request. See the [API reference](docs/API_REFERENCE.md#observability-metadata).

### Changed

- Methods are classified by what they do, as reads, sends, subscriptions or other methods. See [execution classes](docs/RPC_STANDARDS.md#execution-classes).
- Relay-native submission methods, bundle methods and simulations of signed transactions are now sends. An unregistered method whose params carry a signed transaction is also a send and runs once, so a transaction policy keeps its bytes on the transaction providers.
- A learned method refusal now skips that upstream for the method while another candidate remains, and methods outside the registry learn sooner. The final candidate is always kept, and a provider override bypasses learned refusals.
- `mix lasso.probe` reports every transaction submission method as unverifiable.

### Security

- Update Ecto to 3.14.3 to address the query-cache memory exhaustion advisory (EEF-CVE-2026-118391).

### Compatibility

- Profiles without a `transactions` block keep ordinary routing for `eth_sendRawTransaction`.
- `execution_safety` now has four values: `replay_safe`, `raw_transaction_broadcast`, `subscription` and `unknown`. Update anything that matches on the removed values.

## [0.7.1] - 2026-10-30

### Security

- Update Phoenix HTML to 4.4.0 and ssl_verify_fun to 1.1.8 to address attribute-injection (CVE-2026-117645) and TLS hostname-verification (CVE-2026-117666) advisories.

### Changed

- The three `LASSO_PROVIDER_KNOWLEDGE_*_MODE` variables accept `on`/`off`, `true`/`false` and `1`/`0` in any case. Other values still fail startup.
- Startup logs a warning when `LW_BETA` is set, naming `BALANCED_FAST_BETA` as its replacement. `LW_BETA` has not been read since v0.6.0.

### Documentation

- Complete the v0.7.0 compatibility notes: `eth_getLogs` range-limit failover and missing-block recovery are always on, and the YAML `null` validation note applies to profiles that never loaded on earlier releases.

## [0.7.0] - 2026-10-29

### Added

- Learned provider limits are on by default. When an upstream repeatedly refuses a method, lacks the history a request needs, or rejects an `eth_getLogs` range, Lasso learns that from live traffic and defers the upstream behind alternatives for matching requests. The upstream stays available as a last resort, and a learned limit expires or is withdrawn when the upstream later serves what it refused. Operator-declared capabilities always take precedence over learned limits. Turn each kind off independently with `LASSO_PROVIDER_KNOWLEDGE_METHOD_REFUSAL_MODE`, `LASSO_PROVIDER_KNOWLEDGE_HISTORICAL_DEPTH_MODE` or `LASSO_PROVIDER_KNOWLEDGE_SPAN_LIMIT_MODE` set to `off`. Learned state is local to each node and relearned after a restart. Opt-in request metadata, local diagnostics and `/metrics` series show deferrals that changed the order and limits withdrawn by a later success. See [routing](docs/ROUTING.md) and [configuration](docs/CONFIGURATION.md).

- `config/examples/chainstack.yml` profile template for Chainstack Global Nodes on Ethereum, Base, and Arbitrum. One `CHAINSTACK_MULTICHAIN_TOKEN` multichain auth token authorizes every chain. Chainstack is `priority: 1` with keyless public fallbacks on each chain; route through `/rpc/profile/chainstack/priority/:chain` to keep it primary. The template caps `eth_getLogs` at the Developer plan range and classifies Chainstack's disabled-tracer error so the request fails over to another provider when one supports it. See [provider templates](docs/CONFIGURATION.md#provider-templates).

### Compatibility

- Routing order can now change on its own: an upstream with a learned limit is tried after alternatives for matching requests. Set the three `LASSO_PROVIDER_KNOWLEDGE_*_MODE` variables to `off` to keep v0.6.0 ordering.
- An upstream's `eth_getLogs` range or result-size error now fails over to the remaining providers instead of returning immediately. The client receives the range error only when no provider serves the request. Each such request can make up to two extra upstream calls. Declare `capabilities.limits.max_block_range` on providers with known limits so Lasso skips them for larger ranges before dispatch. The learned-limit switches do not disable this.
- A `null` answer for a numeric block from `eth_getBlockByNumber`, `eth_getBlockReceipts` or `eth_getBlockTransactionCountByNumber`, or empty `eth_getLogs` from an upstream whose head is below `toBlock`, is retried once on another upstream with fresh evidence of that block. The client receives the alternate's answer, or the original if the alternate fails. The learned-limit switches do not disable this.
- Capability list fields must be lists. File profiles have rejected YAML `null` for `unsupported_methods`, `unsupported_categories` and `limits.block_age_methods` since v0.3.4, so profiles that load on earlier releases are unaffected; write `[]` for no declarations.
- No profile, publication-journal or benchmark-history migration.

## [0.6.0] - 2026-10-16

### Added

- Bounded selection and exhaustion diagnostics identify admission gates and precise internal failure causes while preserving caller-facing error categories. Prometheus selection labels are bounded, and sampled routing outcome counters are explicitly identified as diagnostics.
- `POST /rpc/priority/:chain` and `/rpc/profile/:profile/priority/:chain` route requests with the `priority` strategy. WebSocket clients can connect at `/ws/rpc/priority/:chain`, which previously resolved `priority` as the chain name.

### Changed

- Load-balanced selection gives each physical upstream one first-pick share and tries distinct upstreams before sibling transports for replay-safe reads, within the existing dispatch budget and availability tiers.
- The `latency-weighted` strategy is now `balanced-fast`, positioned between `load-balanced` and `fastest`. `latency-weighted` stays a permanent alias in HTTP and WebSocket URLs and the `strategy` query parameter, and routes identically. `lasso_meta.strategy` and request logs report `balanced_fast`, and the dashboard shows Balanced Fast. The module is `Lasso.RPC.Strategies.BalancedFast`, and its exponent is set with `BALANCED_FAST_BETA` (application key `:balanced_fast_beta`); `LW_BETA` is no longer read.
- `GET /api/ready` without parameters now reports replica readiness: configuration loaded, catalog published, and distribution running when clustering is configured. It no longer reflects upstream state, so a dead upstream no longer takes every replica out of service. `?profile=&chain=` keeps the strict upstream-backed check, and `?profile=` alone still checks every chain in that profile. The scoped check now counts half-open HTTP routes with recovery capacity as eligible, as routing admits them.

### Fixed

- Keep routing on the matching published catalog while replacement configuration is prepared. Batch profile warming publishes validated changes together, repairs missing workers without republishing unchanged profiles, and preserves the previous catalog and controls when a candidate fails.
- Account for retained JSON-RPC errors within response memory limits. Release superseded and abandoned payloads, and retain worker ownership until the recipient adopts a result. Linked-parent shutdown cancels execution before another upstream send.
- Fence physical quota feedback by breaker epoch and prevent stale responses from degrading replacement-generation learning.
- Render dashboard method statistics when duration samples are absent.
- Keep instance shutdown responsive during WebSocket handshakes and retain bounded, redacted close evidence for connection recovery diagnostics.
- Replay-safe reads can fail over explicit provider plan restrictions reported as invalid requests. Error classification retains nonserialized resolution provenance without changing the customer JSON-RPC shape.
- Prometheus scrapes use cached routing head evidence rather than waiting on a head owner.
- `balanced-fast` no longer fails a request when a provider's mean successful latency reads 0. Weighting treats a zero mean as unmeasured, as qualification already does.
- A request that ends unsuccessfully after every upstream it reached rejected the method returns that upstream's `-32601` with its message and data instead of `-32000`, unless a later candidate failed before dispatch, in which case the availability error is returned. A `-32601` mixed with another outcome, such as a provider failure, quota exhaustion, or timeout, no longer becomes the answer because it happened to come last; the caller receives the other outcome's error or the availability error. Retry behavior is unchanged: replay-safe reads continue to another upstream within their attempt budget, and unknown methods and `eth_sendRawTransaction` keep their single dispatch.
- Concurrent first observations of a request series share one `lasso_rpc_requests_total` row instead of splitting into duplicate samples. Route totals are documented as exact while their routing scope stays published.
- Exporter failures stay inside the exporter: a raising `MetricsScope` hook drops the observation and is counted, route-total reads keep their previous values, and telemetry handlers stay attached. Route totals count successes and errors separately, so neither moves backwards under concurrency, and are limited to 2,048 series per node.
- A `RELEASE_COOKIE` that starts with `+` or `-` is now used as the distribution cookie, prefixed with `lasso`. `erl` parsed such a value as a flag: a leading `+` stopped the node before boot with `bad -n option`, which hits about 1 in 64 random base64 cookies, and a leading `-` was dropped, so the node used `~/.erlang.cookie` and could not cluster with nodes on other hosts. Release commands print a warning, and nodes and operator commands that share the configured value still agree.

### Security

- Update Decimal to 3.1.2 to address its rounding allocation advisory.

### Compatibility

- Rename `LW_BETA` to `BALANCED_FAST_BETA` (application key `:balanced_fast_beta`). The old optional tuning variable is no longer read.
- Existing `latency-weighted` HTTP/WebSocket URLs and `strategy` values keep working as permanent aliases of `balanced-fast`; response metadata and logs report `balanced_fast`.
- `/api/ready` without parameters now reports replica readiness. Load balancers that relied on upstream-backed readiness should use `/api/ready?profile=PROFILE&chain=CHAIN` for their route.
- No required YAML profile schema, publication-journal migration, or benchmark-history migration. Preserve configured profiles, secrets, journal data and history when replacing containers. After global publication enrollment, rollback still requires a compatible binary or the documented coordinated disable procedure.
- Signed raw transactions retain one upstream dispatch; no automatic resend is introduced. Client authentication remains the operator's reverse-proxy/network responsibility.

## [0.5.1] - 2026-10-06

### Added

- Expand `/metrics` into a bounded operator contract with conventional names for routed latency, non-success upstream attempts, failovers, circuit admission, WebSocket and subscription continuity, stream memory, credential health and BEAM runtime, plus a Grafana dashboard (`docs/grafana/lasso-core-v1.json`).
- Add opt-in OpenTelemetry tracing with W3C trace context propagation and JSON-log trace correlation. Tracing is disabled by default and never affects routing results.
- Export exact per-route request totals (`lasso_rpc_route_requests_total`, `lasso_rpc_route_duration_seconds_total`, `lasso_rpc_route_detail_sampled_out_total`) read from the request aggregate counters, so throughput and success ratios no longer depend on sampled diagnostics.
- Add `Lasso.Observability.MetricsScope` so multi-tenant hosts can bound profile, chain and provider label values and choose which routes the scrape-time families cover.

### Changed

- `lasso_provider_head_lag_blocks` reports routing's own per-transport assessment against each route's routing plan and gains a `transport` label. Transports routing cannot assess have no sample.
- `lasso_upstream_attempts_total` gains `profile` and `origin` labels, separating client-driven upstream failures from probes and other system traffic.
- Request aggregate counters persist across catalog rebuilds while their routing scope stays published.

### Fixed

- Restore provider eligibility when a 429 rate-limit cooldown expires. Preserve monotonic deadlines even when their values are negative; v0.5.0 could leave a provider rate-limited until restart after its first 429. Anyone whose providers return 429 should upgrade; restarting only masks the issue.
- Record successful upstream execution before a terminal head-policy rejection, preserving accurate provider health and attempt diagnostics.

### Compatibility

- No required profile schema or publication-journal migration. Retain existing journals and follow the documented replacement procedure for enrolled global deployments.
- This patch includes the additive observability features listed above. OpenTelemetry remains opt-in and disabled by default.
- Prometheus consumers should review the new metric families and the added `transport`, `profile`, and `origin` labels described above.

## [0.5.0] - 2026-09-28

### Added

- Add a route-readiness endpoint, node-local Prometheus metrics, JSON console logging, safe `check-config` and `reload` release commands, and authenticated Caddy/nginx deployment examples. Health still means process health; readiness and an upstream-backed RPC call provide separate evidence.
- Expose profile-scoped, transport-qualified head observations and routing decisions. Bounded method-family evidence and opt-in exploration help select an eligible upstream without changing JSON-RPC request shapes.
- Add a standalone provider discovery CLI with bounded method, limit, archive, and WebSocket probes. Quiet subscriptions are reported as accepted rather than proven supported; malformed responses and mismatched chain identities do not establish capability evidence.
- Extend native AMD64 and ARM64 container acceptance to exercise operator endpoints, proxy configuration, reload, and optional publication-journal continuity.

### Changed

- Bound HTTP response retention, upstream dispatch, WebSocket frame/event ingress, subscription recovery buffers, and retry backfill within existing request and continuity budgets. Release response capacity when a successful upstream response is rejected or abandoned.
- Discard an HTTP/1 checkout after a receive timeout so an unfinished response cannot be reused by a later request. This adds a lightweight linked task around each bounded HTTP dispatch while Finch's upstream timeout behavior remains unresolved.
- Carry Finch send observations across that checkout task so proven predispatch failures remain retryable, while started or confirmed sends cannot be mislabeled safe to replay.
- Recover stale or restarted WebSocket subscriptions through the continuity coordinator and bounded replay outside the per-chain pool, keeping other subscription keys responsive while an upstream subscribe stalls.
- Preserve distinct provider opportunities during replay-safe fallback, qualify head and archive evidence before routing, and retain final upstream error attribution. An oversized `eth_getLogs` range now returns a range-actionable error where the upstream identifies that constraint.
- Surface sustained upstream credential failures in sanitized operator diagnostics. Reconcile provider removal and supervisor recovery without publishing stale channels, and keep WebSocket recovery tied to the current connection and configured replay horizon.

### Security

- Upgrade Mint to 1.11.0 and HPAX to 1.1.0 for the newly published HTTP framing and HTTP/2 fixes. Keep operator ingress authentication, request limits, and TLS at the network or reverse-proxy boundary; Core does not supply client identity or billing.

### Compatibility

- No required profile schema or publication-journal migration. Existing `off`, `local`, and optional `global` continuity modes remain; keep the existing journal and use the documented coordinated replacement procedure for enrolled global deployments.
- Stricter JSON-RPC envelope, method-parameter, provider-capability, and discovery-response validation can reject malformed inputs that earlier versions forwarded or treated as evidence. Check custom profiles with `check-config` before reloading; a rejected reload retains the active configuration.
- Prometheus counters and readiness are local to each node. Head observations are bounded evidence, not finality or proof of arbitrary RPC execution. Provider quotas, archive depth, subscription recovery, and sustained workload capacity still require qualification against the operator's upstreams.

## [0.4.5] - 2026-09-23

### Security

- Upgrade Phoenix to 1.8.14, Cowboy to 2.19.0, Cowlib to 2.20.0, and Ranch to 2.3.0. Cowlib 2.20.0 resolves `CVE-2026-43971`; the two remaining acknowledged Cowlib advisories affect encoder paths Lasso does not call.

### Fixed

- Correct Public Arbitrum archive routing: thirdweb and Blast now serve historical state reads. dRPC, PublicNode, Tenderly, and Nodies remain available for recent traffic but no longer claim historical-state support.
- Keep pinned numeric reads eligible when no fresh head is available to establish their age. Once age is known, requests beyond the configured threshold still require an archival provider.
- Return structured, non-retriable admission errors when a request requires archival support or a transport that no configured provider supplies, without recording an upstream attempt. Explicit invalid-argument evidence also takes precedence over incidental provider, authentication, throttling, or retry wording in the request error.

### Documentation and project operations

- Correct the load-balanced routing summaries to describe bounded distinct-provider fallback for replay-safe reads, while keeping health tiers, recovered-head preference, dispatch limits, and provider capacity constraints explicit.
- Add a provider-neutral migration and canary guide, support and maintainer policies, ownership rules, and structured issue and pull request templates.

### Compatibility

- No configuration or journal migration is required. Retry budgets and method-safety dispatch limits are unchanged.
- Unknown block age no longer establishes an archival requirement for numeric selectors. Requests can reach eligible providers within the normal execution budget; provider responses still drive ordinary failover. Known-old requests retain archival admission.
- EIP-1898 state reads selected by block hash now require an archival provider, because their age cannot be established before dispatch. A chain with no archival provider rejects them at admission.
- The bundled Public Arbitrum provider set changes. Operators with local profile overrides retain their configured routes and should review archival declarations against historical state reads, not header availability alone.
- Lasso OSS continues to require authentication and inbound rate limiting at the operator's ingress boundary.

## [0.4.4] - 2026-09-20

### Fixed

- Give distinct physical provider instances a first pass within each availability tier for load-balanced replay-safe unary fallback, before alternate HTTP/WebSocket routes consume the attempt budget. Alternate transports remain available, and lazy and eager selection follow the same tier ordering.

### Documentation

- Clarify the existing latency-weighted fallback: recent latency measurements receive weighted ordering before shuffled unmeasured routes when no candidate qualifies.

### Compatibility

- No configuration or journal migration is required. The three-dispatch replay-safe budget, original request deadline, candidate admission limits, and existing dispatch rules for transactions, stateful methods, and unknown methods are unchanged.
- Health tiers and explicit recovered-head preference retain precedence. Healthy-sibling deferral is bounded by the cursor's remaining candidate limit; other routing strategies retain their existing behavior.
- Trying another provider first can delay a working alternate transport. A hash selector can still leave more distinct providers eligible than the dispatch budget covers. Historical state availability remains provider-dependent; this release does not certify archive workload coverage or provider capacity.

## [0.4.3] - 2026-09-20

### Fixed

- Reject HTTP dispatch to a physical provider endpoint after a malformed or mismatched `eth_chainId` probe. A later matching probe restores admission; ordinary request successes cannot clear the rejection. Probe results are fenced by configuration generation and observation order, and unrelated configuration reloads retain the rejection.
- Drain buffered orphan log additions and removals in their original per-log order before replacement-block additions during WebSocket recovery, including replacements at different block heights.
- Remove URL user information, paths, queries and fragments from provider diagnostics and catalog endpoint projections. Diagnostic origins still contain the scheme, host and port.
- Update Mint to 1.10.1.

### Documentation and maintenance

- Clarify local/global block protection, hash-pinned state reads, routing metadata, and the boundary between self-hosted Core and hosted Lasso Cloud.
- Document the default mock-backed test suite and the separate PostgreSQL/Anvil integration checks; remove an unused failover policy module.

### Compatibility

- No configuration or journal migration is required. Retain the existing journal and follow the documented replacement procedure for global continuity deployments.
- Unknown HTTP identity keeps normal admission until a probe provides evidence. The guard does not infer WebSocket identity from an HTTP endpoint or attest arbitrary provider responses.
- Core deduplicates positive and removed logs separately. Repeated removal and re-addition of the same log within the deduplication window is not fully modeled; this release does not guarantee recovery through every repeated reorg sequence.
- Historical state availability and provider capacity remain provider-dependent. These fixes do not qualify hosted Public or Premium profiles for archive workloads.

## [0.4.2] - 2026-09-11

### Changed

- Local block continuity captures the mandatory floor once per request and atomically retains the greatest accepted height. Sequential nonoverlapping requests within one application generation remain nondecreasing; overlapping responses can complete out of height order.
- Connected BEAM instances exchange accepted-height hints through bounded background work. Hints prefer suitable providers without raising the local admission floor or removing valid fallbacks. Local mode requires no publication database or peer acknowledgment. Recovery after an application restart or node switch is best effort, with no promised time or block-gap bound.
- Provider preference uses transport observations with the captured route's freshness settings. Existing health, capability, explicit override and fallback-group rules retain precedence; a stalled preferred provider leaves time for a valid fallback within the existing request deadline.

### Fixed

- Propagate committed publication snapshots between runtimes and retry stale closure acknowledgments from already received revisions, avoiding extra journal reads at cutover. Preserve periodic recovery, boot checks, durable closure, and the invalidation topic used by older runtimes; no schema or configuration changes are required.

- Reconcile journal inventory in one supervised background task, allowing committed updates to proceed while a read is slow. Stale inventory results cannot regress a newer publication; cold bootstrap still requires a successful inventory.

- Avoid serialized journal transactions for locally ineligible block proposals and unchanged readiness evidence. Provider checks continue so anchor, provider, floor and freshness changes can still drive publication; observation timestamps alone no longer repeat readiness writes. No configuration or journal migration is required.

### Compatibility

- Existing `off`, `local` and `global` configuration values remain valid. Global retains its durable coordinated contract and journal/membership requirements. Explicit number/hash state reads retain their targets. Local floors and hints are volatile application state; losing all copies loses that history.
- Local choices still require an eligible provider response and can fail when a provider regresses and every fallback is unavailable or quota-limited. This release does not add a retained-response cache or certify any customer's provider capacity.

## [0.4.1] - 2026-09-10

### Fixed

- Acknowledge closed publication gates concurrently across scopes, with at most four acknowledgment tasks independent of provider probes. Cross-region database latency no longer accumulates serially across all closing scopes. Gates still require durable acknowledgment before a newer publication can open; request deadlines and selectors are unchanged.

- Supervise the coordinator and its background tasks together, so a coordinator crash stops blocked tasks before replacement work starts.

### Compatibility

- No configuration or journal migration changes. Upgrade from v0.4.0 using the existing graceful replacement procedure and retain acknowledged history. Binaries predating global publication remain unsafe after enrollment.

## [0.4.0] - 2026-09-10

### Added

- Opt-in `global` block continuity: profile/chain block choices use a durable fleet publication, with local serving grants and no per-request PostgreSQL lookup. Repeated heights are allowed; stale or unavailable publication returns an error.
- Optional PostgreSQL journal, explicit install/upgrade command, and release-console operations for membership, graceful replacement and retained-floor recovery. Ordinary `off` and instance-only `local` deployments require no database server.
- Standard hash-pinned logical-read guide and executable viem/SEL/Multicall/worker example, including query deadlines, bounded routing evidence and whole-query reorg recovery.
- Browser-readable profile, request and routing metadata for local and upstream responses.

### Compatibility

- The policy covers `eth_blockNumber` and `eth_getBlockByNumber("latest", ...)`. State reads retain their original number/hash/tag; applications propagate one hash through the complete logical request.
- Global deployments must retain one journal and a complete, explicitly managed instance roster. Do not delete or restore older journal history while serving the same protected profile identities. See the publication operations guide before enabling or rolling back.
- Provider-observed canonicality is not finality or proof of arbitrary `eth_call` execution. One provider is supported without provider redundancy.


## [0.3.6] - 2026-09-08

### Fixed

- Restore the routing catalog automatically after its owner restarts. Failed recovery publications discard their unfinished tables and retry without requiring a configuration reload.

## [0.3.5] - 2026-09-07

### Fixed

- New profiles can subscribe through shared WebSocket upstreams after configuration reload without restarting the node. Routing eligibility reads the physical connection state instead of requiring a pre-existing profile channel cache entry.
- Exclude disconnected WebSocket upstreams even when profile channel caches still contain their wrappers; publish connected state before notifying consumers.
- Container acceptance checks cover subscription acknowledgment, block delivery, and unsubscribe for newly reloaded profiles sharing existing connections.

### Compatibility

- No YAML schema or storage migration. Distribute and reload profile files on each node; environment and mount changes still require recreation. Existing v0.3.4 installations should retain the restart workaround until upgraded.

### Distribution

- Publish versioned AMD64/ARM64 container images with anonymous installation checks, build provenance, SBOMs, and signed publication attestations.
- Attach a standalone Compose recipe and native verification reports to each container release; document installation, custom profiles, image pinning, migration, and rollback.
- Pass an optional local `.env` file into source-built Compose containers so provider credentials reach the running application.

## [0.3.4] - 2026-09-07

### Compatibility

- Configuration validation now rejects unsupported settings that were previously ignored. Check custom profiles against `docs/CONFIGURATION.md` before upgrading; the bundled profiles use the supported schema. A rejected reload retains the active configuration.

### Configuration and operator controls

- Reject unsupported YAML fields, invalid values, duplicate provider IDs, and unresolved credentials before activation; retain the active configuration on a failed reload or missing public profile.
- Honor profile WebSocket backfill limits and application circuit-breaker thresholds. Read the documented `LW_BETA` setting.
- Clamp request tester rates across profile changes and distinguish HTTP strategy selection from priority-based subscriptions.
- Correct obsolete provider capability settings in the example profiles. Remove unused configuration facades, controls, and logging claims; document the supported routing and observability contracts.

### Changed

- Run Docker containers as UID/GID 10001 with a smaller runtime image, an image health check, and OCI source/license metadata
- Add a Compose deployment with persistent profiles/history, a read-only root filesystem, and upgrade guidance

### Fixed

- Load the profiles seeded under `LASSO_DATA_DIR` and allow explicit runtime profile/history directories
- Resolve benchmark snapshot storage when the collector starts instead of when the code is compiled
- Use local HTTP URLs and persistent storage in the Docker helper
- Stop and clear request tester runs when switching between profiles, including profiles with identical chain lists
- Keep the profile selector accessible above floating dashboard panels

## [0.3.3] - 2026-09-07

### Changed

- Made setup, deployment, configuration, and contributor documentation self-contained
- Removed unused profile-downgrade and crawler-preview plugs, unreachable editing forms, and unused landing-page assets
- Removed private lint extensions, unrelated vendor tooling, and obsolete planning documents

### Fixed

- Derived metrics API success rates, latency samples, and provider counts from actual local measurements; unavailable counters return `null`
- Included the dashboard favicon in Docker builds
- Corrected asset-build prerequisites, provider-credential examples, VM metrics defaults, and test commands
- Clarified dashboard access controls and removed unsupported performance estimates

## [0.3.2] - 2026-09-07

### Changed

- Refreshed the self-hosted dashboard with shared topology styling, chain logos, touch/pinch navigation, responsive details, and an HTTP/WebSocket request tester
- Documented file-based profile management and configuration reloads
- Made provider status reflect transport availability and observation freshness; unavailable measurements display as unknown

### Fixed

- Updated Mint to 1.10.0 to address the September 2026 security advisories
- Preserved upstream JSON-RPC error codes and data, refined quota/revert classification, and handled HTTP error bodies consistently
- Recognized method-specific block selectors without misclassifying transaction hashes as historical block requests
- Removed credential-bearing paths and query strings from displayed provider endpoints
- Preserved final request-tester outcomes when stopping and counted JSON-RPC errors returned with HTTP 200 as errors
- Loaded metrics from bulk cache completion and rejected stale results after profile switches
- Guarded invalid dashboard tabs and chain identifiers, empty-profile metrics, and tester profile changes
- Stabilized WebSocket recovery tests by waiting for the recovery transition

### Documentation

- Documented YAML profile reloads and clarified that tester rate settings do not enforce client quotas

## [0.3.1] - 2026-09-04

### Fixed

- Time-aligned fast-chain consensus using bounded HTTP observation credit while preserving WebSocket heads as direct evidence
- Rejected stale block observations from provider lag decisions instead of manufacturing current synchronization state
- Stored each worker's effective freshness and polling cadence with block-height observations so routing and dashboard status share one contract

## [0.3.0] - 2026-08-28

### Added

- Bounded request execution with explicit ownership, deadlines, byte budgets, terminal facts, and projection lanes for HTTP and WebSocket traffic
- Precompiled routing plans, candidate cursors, and bounded routing evidence used by every public selection strategy
- Generation-bound transport dispatch and strict upstream JSON-RPC response validation
- A validated Mint WebSocket client that resolves each configured origin once, pins the connection to that address set, and preserves the original HTTP and TLS authority
- Cluster-aware circuit-breaker admission, recovery control, and transport diagnostics

### Changed

- Upgraded the release runtime to Erlang/OTP 28 and the routing stack to Phoenix 1.8 and Finch 0.23
- Reworked provider selection to defer cold evidence, reuse immutable routing state, and avoid unnecessary materialization on the request path
- Strengthened WebSocket subscription ownership, reconnection, gap-fill bounds, and stale-generation handling
- Aggregated request and dashboard diagnostics through bounded local projection lanes
- Kept self-hosted localhost and private-network providers supported while pinning each WebSocket connection to its resolved address set

### Fixed

- Applied provider-specific error rules consistently to live HTTP and WebSocket transports
- Preserved provider metadata on WebSocket errors and classified structural execution evidence before ambiguous provider messages
- Prevented stale or cancelled transport attempts from being accepted after their request owner or connection generation changed
- Made provider capability reads safe when configuration fields are absent
- Corrected dashboard routing counters, provider details, and cluster-wide activity reconciliation
- Hardened response-size admission, batch accounting, circuit recovery races, and WebSocket continuity cleanup

## [0.2.0] - 2026-08-05

### Fixed

- Updated Cowboy to 2.18.0 and Cowlib to 2.19.0 to remediate the HTTP header parsing and HPACK/QPACK memory-exhaustion advisories reported by `mix hex.audit`
- `run-docker.sh` now provides the production-required `LASSO_NODE_ID` for local Docker runs, preventing a startup failure on a clean checkout
- Added standard `mix assets.setup`, `mix assets.build`, and `mix assets.deploy` aliases so local and release asset builds use the same commands

- `/api/health` no longer returns 500 on single-node deployments (missing `regions` field on cluster topology)
- Invalid provider override (e.g. `/rpc/provider/nonexistent/ethereum`) now returns a clean `-32602 "Provider not found"` error instead of a misleading "All circuits open" exhaustion message
- WebSocket connections to unknown profiles (`/ws/rpc/profile/zzz/...`) and unknown provider overrides (`/ws/rpc/provider/ghost/...`) are now rejected at handshake; previously they silently fell back to default routing and returned subscription IDs that never delivered events

### Documentation

- Aligned public setup, API, deployment, configuration, and architecture docs with the canonical `public` profile, current routes, and the OSS authentication model

### Changed

- Lasso RPC is now licensed under Apache-2.0 to support broader self-hosting, distribution, and commercial embedding
- Profiles are now loaded exclusively from YAML files in `config/profiles/`; profile slugs are opaque routing IDs, chain aliases resolve to positive integer EIP-155 IDs internally, and `default` remains an alias for `public`
- Configuration reloads publish a complete new snapshot only after validation; malformed YAML or invalid chain IDs leave the last known-good snapshot active. A cold restart loads profiles from disk before routing begins
- Dashboard and RPC routes accept both configured chain aliases and decimal chain IDs, while WebSocket startup attempts are jittered to avoid synchronized upstream handshakes
- Default profile (`config/profiles/default.yml`) removed in favor of the canonical `public` profile; existing `default` slug requests still work via the alias system, eliminating the `Duplicate chain IDs detected across profiles` startup warning
- `public` profile pruned of broken provider configurations: removed dead WebSocket URLs from LlamaRPC (Ethereum and Base), removed unreachable `arbitrum_meowrpc` (TLS failure), removed `base_sepolia_onfinality` (returns 401 Unauthorized)
- Removed undefined optional lint-check warnings
- Hardcoded `"default"` string fallbacks across controllers, plugs, and dashboard components replaced with `Lasso.Config.ProfileValidator.default_profile/0` to remove a class of single-source-of-truth drift bugs
- `HealthController` topology logic extracted to `Lasso.Cluster.HealthTopology` and shared with the cloud variant so the OSS/cloud controllers can no longer drift independently
- Several integration tests strengthened from `assert error != nil` to assert the specific `JSONRPC.Error` shape, code, and category — closes a regression channel that had previously masked a bug fix being lost during sync

## [0.1.0] - 2026-01-06

### Added

- Multi-provider, multi-chain Ethereum JSON-RPC proxy for HTTP and WebSocket
- Intelligent routing strategies: fastest, load-balanced, latency-weighted
- Per-method, per-transport latency benchmarking
- Profile system for isolated routing configurations (dev/staging/prod/multi-tenant)
- Circuit breakers with per-provider, per-transport state
- WebSocket subscription multiplexing with gap-filling on provider failover
- LiveView real-time dashboard with:
  - Provider health monitoring
  - Routing decision breakdowns
  - Per-method latency metrics
  - Issue logs and circuit breaker state
  - RPC load testing interface
- Transport-aware failover and retry logic
- Configurable rate limiting per profile
- OpenTelemetry integration for observability
- Support for Ethereum, Base, and extensible to other EVM chains
- Pre-configured public provider support (LlamaRPC, PublicNode, DRPC, etc.)

### Documentation

- Comprehensive README with quick start guide
- Architecture documentation (ARCHITECTURE.md)
- Testing guide (TESTING.md)
- Observability setup (OBSERVABILITY.md)
- RPC standards compliance (RPC_STANDARDS.md)
- Contributing guidelines (CONTRIBUTING.md)
- Security policy (SECURITY.md)

### Infrastructure

- Docker support with multi-stage builds
- GitHub Actions CI pipeline (test, lint, type-check)
- Credo and Dialyzer static analysis
- Comprehensive test suite (unit + integration)

[Unreleased]: https://github.com/jaxernst/lasso-rpc/compare/v0.17.0...HEAD
[0.17.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.16.2...v0.17.0
[0.16.2]: https://github.com/jaxernst/lasso-rpc/compare/v0.16.1...v0.16.2
[0.16.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.15.1...v0.16.1
[0.16.0]: https://github.com/jaxernst/lasso-rpc/releases/tag/v0.16.1
[0.15.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.15.0...v0.15.1
[0.15.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.6...v0.9.0
[0.8.6]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.5...v0.8.6
[0.8.5]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.4...v0.8.5
[0.8.4]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.3...v0.8.4
[0.8.3]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.2...v0.8.3
[0.8.2]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.5...v0.5.0
[0.4.5]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.4...v0.4.5
[0.4.4]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.3...v0.4.4
[0.4.3]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.6...v0.4.0
[0.3.6]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.5...v0.3.6
[0.3.5]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.4...v0.3.5
[0.3.4]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.3...v0.3.4
[0.3.3]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.2...v0.3.3
[0.3.2]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/jaxernst/lasso-rpc/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/jaxernst/lasso-rpc/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/jaxernst/lasso-rpc/releases/tag/v0.1.0
