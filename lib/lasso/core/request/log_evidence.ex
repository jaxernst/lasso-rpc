defmodule Lasso.RPC.LogEvidence do
  @moduledoc """
  Checks a covered `eth_getLogs` answer against its blocks' headers and receipts before the
  request accepts it, when the chain of the profile the request is routed under sets
  `verify_logs: full`; otherwise the request makes no evidence read and keeps nothing.
  `LassoCore.LogEvidence` decides coverage and the verdict; `Lasso.RPC.LogProof` verifies the
  evidence.

  When the request sends its first logs attempt, each covered block not cached gets one fetch,
  joined by other requests while younger than `wait_ms/0`. It reads the header, then the receipts
  when a waiting filter's bloom admits the block, unless the node holds the block under that hash.
  Once an answer's rows name the block, its receipts are read beside the header, not after it.
  The header's hash proves receipts from any of the fetch's routes, so they come from the one that
  has answered them soonest, as `LassoCore.LogEvidence.receipts_source/3` decides; when that one
  fails, the header's route is asked.
  Reads are system reads outside the send budget, on routes a system selection returns from the
  profile's routes for all three evidence methods, in the request's admitted scope and under its
  exclusions, over HTTP unless the request pins a transport, or, for a request pinned to a
  provider, its own next candidates; never on a route with a declared request budget or a refusal
  of an evidence method. Other upstream instances go first in the selection's order, then the
  answering one, and last, for ten seconds, a route whose reads failed or ended after the wait,
  as `LassoCore.LogEvidence.source_order/3` decides. One route's reads get at most 2 s in total.
  When they fail or their evidence does not verify, the fetch takes the header from one more route
  while a request it serves is still running, except for a numbered block above the known head, so
  a poll for a block that does not exist yet costs one header read.
  With `:lasso, :log_evidence_early` on, `read_ahead/3` reads each new block's receipts once, as an
  upstream announces it, while a chain's logs are being checked, and a check that needs them joins
  that read.
  `Lasso.RPC.LogEvidence.Cache` keeps what verifies. A fetch belongs to the request's profile; the
  request that starts it chooses its routes, and others in the profile may join it.

  An answer waits for evidence at most `wait_ms/0` per request, and never within 50 ms of the
  deadline. Missing or unreadable evidence alone leaves it unchanged and unverified; an answer
  already held or disputed can still be replaced, or end in the dispute error. A node runs at most
  32 fetches, and each header read for one answer counts as one: with none free it is not made,
  which leaves that header missing and says nothing about its provider.
  Within that wait, rows in a block proven only by its bloom get its receipts from a further
  fetch. No header proves logs wrong; only receipts do. Rows naming another block than the
  evidence's are judged by that block's receipts, read by hash. An answer with no row in a
  numbered block whose receipts have logs for it may come from another block at that height, so
  neither it nor those logs are served: the request ends in the dispute error.
  Only a contradiction rejects the answer, which then fails over like a typed head-policy
  rejection.
  """

  require Logger

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.LogBlocks
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.{ChainState, Channel, LogProof, RequestContext, RequestOptions}
  alias Lasso.RPC.LogEvidence.Cache
  alias Lasso.RPC.ProviderKnowledge.{Effects, Evidence}
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestPipeline
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.RoutingPlan
  alias Lasso.RPC.Selection
  alias Lasso.RPC.Selection.{CandidateCursor, SiblingLast}
  alias LassoCore.LogEvidence

  @table :lasso_log_evidence
  @wait_ms 500
  @route_ms 2_000
  @refusals [:method_not_found, :capability_violation]
  @delivery_reserve_us 50_000
  @max_fetches 32
  @lookahead 3
  @searched_us 300_000_000
  @announced_heights 64
  @decoders %{null: nil, object_finish: &__MODULE__.__object_finish__/2}
  @receipts_heap_words 262_144
  @rows_heap_words 8_388_608
  @event [:lasso, :rpc, :log_evidence]
  @methods ["eth_getBlockByNumber", "eth_getBlockByHash", "eth_getBlockReceipts"]
  @type plan :: map() | {:uncovered, atom()} | :off | nil

  @spec create_table!() :: atom()
  def create_table! do
    Cache.create_tables!()
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
  end

  @doc "The most an answer waits for evidence, per request."
  @spec wait_ms() :: pos_integer()
  def wait_ms, do: @wait_ms

  @doc """
  Whether the operator allows the check. True unless the `:lasso, :log_evidence` application
  setting is `false`, read per request, so an operator can stop the evidence reads on a running
  node with `Application.put_env(:lasso, :log_evidence, false)`. It never turns the check on for
  a chain whose profile leaves `verify_logs` off.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:lasso, :log_evidence, true) != false

  @doc """
  Starts the evidence for a client's logs request as it sends its first attempt, when the
  captured routing plan's `verify_logs` level is `full` and the operator has not stopped the
  check. Otherwise the check is `:off` for the whole request, so a profile reloaded between two
  attempts changes nothing. Any other request, a system read among them, has no plan.
  """
  @spec start(nil, map()) :: plan()
  def start(
        nil,
        %{
          ctx: %{method: "eth_getLogs", opts: %{request_origin: :client}} = ctx,
          channel: %Channel{} = channel
        } = walk
      ) do
    case enabled?() && level(ctx) == "full" && LogEvidence.coverage(ctx.params) do
      {:covered, selectors, filter} ->
        candidates = {channel, evidence_routes(ctx, walk.rest)}
        note_search({ctx.chain_id, channel.profile}, candidates)
        begin({ctx.chain_id, channel.profile}, selectors, filter, candidates, share(ctx))

      {:uncovered, _reason} = uncovered ->
        uncovered

      false ->
        :off
    end
  rescue
    error ->
      Logger.warning("Log evidence not started: #{Exception.message(error)}")
      {:uncovered, :evidence_failed}
  end

  def start(nil, _walk), do: nil

  @doc """
  The `verify_logs` level of the chain in the profile the request is routed under, from the
  routing plan the request captured: the one place a request reads it.
  """
  @spec level(RequestContext.t()) :: String.t()
  def level(%{routing_capture: {:ok, _snapshot, %RoutingPlan{verify_logs: level}}}), do: level
  def level(_ctx), do: "off"

  # Evidence comes from the profile's own routes for every evidence method, in the scope the
  # request was admitted with and under its exclusions, so an upstream that serves no logs can
  # still check them. Reads go over HTTP unless the request pins a transport, and a ranked
  # strategy orders them as load balancing does, which spreads the reads. A pinned
  # request keeps its own candidates, so it reads only what its pin allows.
  defp evidence_routes(%{opts: %RequestOptions{provider_override: nil} = opts} = ctx, _rest) do
    profile = ctx.routing_profile || opts.profile

    {:select, profile, opts.profile_admission,
     [
       strategy: if(opts.strategy == :priority, do: :priority, else: :load_balanced),
       transport: opts.transport || :http,
       exclude: opts.exclude_providers
     ]}
  end

  defp evidence_routes(_ctx, rest), do: rest

  @doc """
  Reads the receipts of the block an upstream just announced over `newHeads`, so a later check
  finds them in the cache or joins the read. Off unless the `:lasso, :log_evidence_early`
  application setting is `true`, read per head.

  A chain is read ahead only for five minutes after its last checked logs request, on the routes
  that request would use now, resting ones left out. Each block is read once, when the upstream
  that has answered receipts soonest announces it, among those that announced the block before;
  another one might not have the block yet. A block a check is already reading is left to it.
  Nothing is retried: a block whose read failed is read when a check needs it.
  """
  @spec read_ahead(pos_integer(), String.t(), non_neg_integer()) :: :ok
  def read_ahead(chain_id, instance_id, number) do
    with true <- early?(),
         {:ok, scope, candidates} <- searched(chain_id),
         [header | _] <-
           for(
             %{instance_id: ^instance_id} = h <- HeldHeaders.at(chain_id, number),
             not :ets.member(@table, {chain_id, :ahead, h.hash}),
             do: h
           ) do
      read = fn -> ahead(scope, candidates, instance_id, header) end
      :erlang.spawn_opt(read, heap(:receipts))
    end

    :ok
  end

  defp early?, do: Application.get_env(:lasso, :log_evidence_early, false) == true and enabled?()

  # A pinned request reads only its own candidates, so it starts no reads ahead of the chain's
  # other requests.
  defp note_search({chain_id, _profile} = scope, {_channel, {:select, _, _, _}} = candidates) do
    if early?(), do: :ets.insert(@table, {{chain_id, :searched}, scope, candidates, now_us()})
    :ok
  end

  defp note_search(_scope, _candidates), do: :ok

  defp searched(chain_id) do
    case :ets.lookup(@table, {chain_id, :searched}) do
      [{_key, scope, candidates, at_us}] ->
        if now_us() - at_us <= @searched_us, do: {:ok, scope, candidates}, else: :quiet

      [] ->
        :quiet
    end
  end

  # The claim stays once the read ends, so an upstream that announces the block later does not
  # repeat it.
  defp ahead({chain_id, _profile} = scope, {channel, routes}, instance_id, header) do
    %{hash: hash, number: number} = header
    until_us = now_us() + @route_ms * 1_000
    {selected, _answering} = candidates(routes, channel, scope, {:hash, hash}, until_us)
    before = for h <- HeldHeaders.at(chain_id, number - 1), do: h.instance_id
    announcing = [instance_id | before]
    routes = for route <- selected, route.instance_id in announcing, usable?(route), do: route
    fetch = %{scope: scope, route: %{instance_id: instance_id}, routes: routes}

    with %Channel{instance_id: ^instance_id} = route <- receipts_source(fetch),
         true <- gives_receipts?(scope, route),
         true <- :ets.insert_new(@table, {{chain_id, :ahead, hash}, number, self()}),
         false <- match?({:verified, _, _}, Cache.get(chain_id, hash)),
         true <- claim_fetch() do
      try do
        read_block(scope, route, header)
      after
        release_fetch()
      end

      old = number - @announced_heights
      spec = {{{chain_id, :ahead, :_}, :"$1", :_}, [{:<, :"$1", old}], [true]}
      :ets.select_delete(@table, [spec])
    end
  end

  defp gives_receipts?(scope, route) do
    not match?({:refused, _at_us}, receipts_note(scope, route)) and
      not LogEvidence.failed_since?(failed_at({scope, route.instance_id}), now_us())
  end

  defp read_block({chain_id, _profile} = scope, route, header) do
    fetch = %{scope: scope, receipts: {:reading, %{route: route, started_us: now_us()}}}

    case upstream_read(route, chain_id, :receipts, {:hash, header.hash}, @route_ms) do
      {:ok, proof} ->
        note_time(fetch)
        evidence = LogProof.bind_receipts(header, proof)
        note_read(fetch, route, evidence, true)
        Cache.put_block(chain_id, evidence, route.instance_id)

      {:error, :receipts_refused} ->
        note_receipts(fetch, route, {:refused, now_us()})

      {:error, reason} ->
        note_read(fetch, route, {:unverified, reason}, true)
    end
  end

  @doc """
  The finding on the walk's accepted logs answer, waiting for missing evidence within the
  request's bound, with the plan carried to the next attempt. The finding holds the verdict,
  whose headers it rests on and the hashes of the blocks it was judged against.
  """
  @spec check(plan(), map()) :: {LogEvidence.finding(), plan()}
  def check({:uncovered, reason} = plan, walk) do
    emit({:unverified, reason}, :none, 0, walk)
    {unverified(reason), plan}
  end

  def check(%{} = plan, walk) do
    if enabled?() do
      verify(plan, walk)
    else
      {finding, _uncovered} = check({:uncovered, :disabled}, walk)
      {finding, plan}
    end
  end

  def check(plan, _walk), do: {unverified(:unreadable_answer), plan}

  defp verify(plan, %{ctx: ctx, attempt: %{decision: {:ok, %Success{} = answer}}} = walk) do
    started_us = now_us()

    {verdict, plan} =
      case rows(answer) do
        {:ok, rows} ->
          until_us = wait_until(plan, ctx, started_us)
          name_blocks(plan, rows)
          plan = await(plan, until_us)
          verdict = LogEvidence.judge(plan.selectors, plan.results, plan.filter, rows)
          {verdict, plan} = prove_rows(verdict, plan, rows, until_us)
          plan = %{plan | backed: false, silent: silent(plan, rows)}
          settle(verdict, plan, rows, walk.channel, until_us)

        _unreadable ->
          {{:unverified, :unreadable_answer}, %{plan | backed: false}}
      end

    waited_us = now_us() - started_us
    finding = finding(verdict, plan.selectors, plan.results, plan.sources, walk.channel)
    emit(verdict, finding.basis, waited_us, walk)
    {finding, %{plan | waited_us: plan.waited_us + waited_us}}
  rescue
    error ->
      Logger.warning("Log evidence check failed: #{Exception.message(error)}")
      {unverified(:evidence_failed), %{plan | backed: false}}
  end

  defp verify(plan, _walk), do: {unverified(:unreadable_answer), plan}

  # Tells each block's fetch the hash the answer's rows name there, so it can read the receipts
  # those rows need beside the header.
  defp name_blocks(plan, rows) do
    named = Map.new(LogEvidence.row_blocks(plan.selectors, rows))

    for {_ref, {selector, pid}} <- plan.owners,
        hash = named[selector],
        do: send(pid, {:named, hash})
  end

  # The numbered blocks the checked answer has no row in, each with its evidence's hash or `nil`.
  defp silent(plan, rows) when is_list(rows),
    do: LogEvidence.unnamed(plan.selectors, plan.results, rows)

  defp silent(_plan, _rows), do: []

  defp unverified(reason), do: LogEvidence.finding({:unverified, reason}, [], %{}, %{}, nil)

  # The finding with its basis judged by operator over the blocks it was judged against: evidence
  # from any upstream of the answering operator, or from one whose operator is unknown, is the
  # answer's own.
  defp finding(verdict, selectors, results, sources, channel) do
    own = SiblingLast.operator(channel)

    sources =
      Map.new(Map.take(sources, selectors), fn {selector, instance} ->
        operator = instance_operator(instance)
        {selector, if(independent?(operator, [own]), do: operator, else: :own)}
      end)

    LogEvidence.finding(verdict, selectors, results, sources, :own)
  end

  @doc """
  Stops delivery of evidence the request no longer waits for. A fetch no other request waits for
  then reads no further route.
  """
  @spec close(plan()) :: :ok
  def close(%{alias: alias, owners: owners, closed: closed}) when is_reference(alias) do
    :atomics.put(closed, 1, 1)
    :erlang.unalias(alias)
    for {ref, _fetch} <- owners, do: Process.demonitor(ref, [:flush])
    :ok
  end

  def close(_plan), do: :ok

  @doc """
  The error a request returns, under `LassoCore.LogEvidence.on_dispute/0`, when upstreams
  disagree about a block and no other upstream settled it.
  """
  @spec dispute_error(Channel.t()) :: Lasso.JSONRPC.Error.t()
  def dispute_error(%Channel{} = channel) do
    Lasso.JSONRPC.Error.new(-32_000, "Upstreams disagree about this block, retry",
      provider_id: channel.provider_id,
      data: %{reason: :sources_disagree},
      category: :provider_error,
      retriable?: true,
      breaker_penalty?: false
    )
  end

  @doc "Counts a request that ended in the dispute error, as `[:lasso, :rpc, :log_evidence, :dispute]`."
  @spec disputed(Channel.t(), integer()) :: :ok
  def disputed(%Channel{provider_id: provider_id}, chain_id),
    do:
      :telemetry.execute(@event ++ [:dispute], %{count: 1}, %{
        chain_id: chain_id,
        provider_id: provider_id
      })

  @doc "The error a request returns when every answer it could use contradicted its evidence."
  @spec contradiction_error(Channel.t(), atom()) :: Lasso.JSONRPC.Error.t()
  def contradiction_error(%Channel{} = channel, reason) do
    Lasso.JSONRPC.Error.new(-32_000, "Upstream logs contradict block evidence",
      provider_id: channel.provider_id,
      data: %{reason: reason},
      category: :provider_error,
      retriable?: true,
      breaker_penalty?: false
    )
  end

  @doc """
  Each side's verdict on the named blocks of two wide `eth_getLogs` answers to `criteria`, in
  the blocks' order, read by `deadline_us` (monotonic microseconds). A block is fetched by the
  hash a side's rows all name, or by number for a fork or when no side names one hash, through
  the same fetch, cache and route order as a covered answer; a fetch this starts reads both
  sides' own upstreams last. A side the evidence's block leaves out is `:contradicted` only on its own upstream's
  header, unless a header from a third upstream names another hash in time. `facts.own_source` names,
  per side, the blocks whose evidence came from that side's own upstream. A by-number block
  whose evidence came from a liar's sibling can leave that liar `:matched` when the other
  side's header fails; that changes the label of a settled answer, never the answer served.
  Without `verify_logs: full` every block is `:unproven` and nothing is read.
  """
  @spec prove(
          RequestContext.t(),
          %{lane: {Channel.t(), iodata()}, peer: {Channel.t(), iodata()}},
          map(),
          [{non_neg_integer(), LassoCore.LogCompare.kind()}],
          integer()
        ) :: {:log_proof, map()}
  def prove(ctx, sides, criteria, blocks, deadline_us) do
    if enabled?() and level(ctx) == "full" and deadline_us > now_us(),
      do: prove_blocks(ctx, sides, criteria, blocks, deadline_us),
      else: unproven(blocks)
  end

  defp prove_blocks(
         ctx,
         %{lane: {lane, _}, peer: {peer, _}} = sides,
         criteria,
         blocks,
         deadline_us
       ) do
    numbers = for {number, _kind} <- blocks, do: number
    rows = block_rows(sides, numbers, deadline_us)
    selectors = Map.new(blocks, fn {number, kind} -> {number, selector(number, kind, rows)} end)
    owners = %{lane: lane.instance_id, peer: peer.instance_id}
    candidates = {lane, evidence_routes(ctx, [])}
    scope = {ctx.chain_id, lane.profile}
    selected = Enum.uniq(Map.values(selectors))
    plan = begin(scope, selected, criteria, candidates, share(ctx), Map.values(owners))

    plan =
      try do
        await(plan, deadline_us)
      after
        close(plan)
      end

    verdicts =
      Map.new(owners, fn {side, _instance} ->
        {side, for(n <- numbers, do: {n, block_verdict(plan, selectors[n], rows[side], n)})}
      end)

    own =
      Map.new(owners, fn {side, instance} ->
        {side, for(n <- numbers, plan.sources[selectors[n]] == instance, do: n)}
      end)

    confirmed = confirm_sides(plan, {sides, rows}, verdicts, selectors, deadline_us)
    {:log_proof, Map.put(confirmed, :facts, %{own_source: own})}
  rescue
    error ->
      Logger.warning("Log block proof failed: #{Exception.message(error)}")
      unproven(blocks)
  catch
    :exit, reason ->
      Logger.warning("Log block proof failed: #{inspect(reason)}")
      unproven(blocks)
  end

  # Each side's rows are read in a process of its own whose heap is capped, so a hostile reply
  # cannot grow the node; a side whose read outgrows it, or is not done by the deadline, is
  # unreadable.
  defp block_rows(sides, numbers, until_us) do
    heap = %{size: @rows_heap_words, kill: true, error_logger: false}

    sides
    |> Enum.map(fn {side, {_channel, raw}} ->
      read = fn -> exit({:rows, LogBlocks.rows(raw, numbers)}) end
      {side, :erlang.spawn_opt(read, [:monitor, max_heap_size: heap])}
    end)
    |> Map.new(fn {side, {pid, ref}} ->
      receive do
        {:DOWN, ^ref, :process, ^pid, {:rows, rows}} -> {side, rows}
        {:DOWN, ^ref, :process, ^pid, _killed} -> {side, :unreadable}
      after
        max(div(until_us - now_us(), 1_000), 0) ->
          Process.exit(pid, :kill)
          Process.demonitor(ref, [:flush])
          {side, :unreadable}
      end
    end)
  end

  defp unproven(blocks) do
    verdicts = for _block <- blocks, do: :unproven
    {:log_proof, %{lane: verdicts, peer: verdicts, facts: %{own_source: %{lane: [], peer: []}}}}
  end

  defp selector(number, :fork, _rows), do: {:number, number}

  defp selector(number, _kind, rows) do
    case Enum.find_value([rows.lane, rows.peer], &named_in(&1, number)) do
      nil -> {:number, number}
      hash -> {:hash, hash}
    end
  end

  defp named_in(%{} = by_block, n) do
    case Map.get(by_block, n) do
      [_ | _] = in_block -> LogEvidence.named_hash(in_block)
      _none -> nil
    end
  end

  defp named_in(_unreadable, _n), do: nil

  defp block_verdict(plan, selector, by_block, number) do
    in_block = if is_map(by_block), do: Map.get(by_block, number, []), else: by_block
    LogEvidence.proven(selector, Map.get(plan.results, selector), plan.filter, in_block)
  end

  # A side the evidence's block leaves out is wrong only when its own upstream's header, read now
  # by number, names the evidence's hash; no other source can convict it. An upstream may answer
  # its header from another node or a cache, so a header from a third upstream, neither the
  # side's, nor the evidence's source, nor one whose rows name the hash, is read with it: naming
  # another hash, it leaves the side unproven, and silent or absent it changes nothing. When the
  # side's own header names another hash, neither side has settled the block, so a side matched
  # there is unproven too. All reads start at once under the proof's deadline, each holding one
  # of the node's fetch slots, and none starts with under a millisecond left, which is where a
  # wait for the deadline can end.
  defp confirm_sides(plan, {sides, rows}, verdicts, selectors, until_us) do
    reads =
      for {side, by} <- verdicts,
          List.keymember?(by, :confirm, 1),
          names_blocks?(plan, elem(sides[side], 0)),
          {n, :confirm} <- by,
          {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <- [
            plan.results[selectors[n]]
          ],
          {channel, _raw} <- [sides[side]],
          until_us - now_us() >= 1_000,
          third <- [third_route(plan, {sides, rows}, {side, n, selectors[n]}, hash, until_us)],
          {role, route} <- [own: channel, third: third],
          %Channel{} <- [route],
          {_pid, ref} <- [counted_header(route, plan, {:number, n}, until_us)],
          into: %{} do
        {ref, {{side, n, role}, hash}}
      end

    outcomes =
      try do
        collect_headers(reads, %{}, until_us)
      after
        for ref <- Map.keys(reads), do: Process.demonitor(ref, [:flush])
      end

    moved = for {{_side, n, :own}, :other} <- outcomes, do: n

    Map.new(verdicts, fn {side, by} ->
      {side,
       for {n, verdict} <- by do
         after_header(verdict, outcomes[{side, n, :own}], outcomes[{side, n, :third}], n in moved)
       end}
    end)
  end

  defp after_header(:confirm, :same, third, _moved?) when third != :other, do: :contradicted
  defp after_header(:confirm, _own, _third, _moved?), do: :unproven
  defp after_header(:matched, _own, _third, true), do: :unproven
  defp after_header(verdict, _own, _third, _moved?), do: verdict

  # A route whose reads failed lately is not asked, since every such proof would wait on it.
  defp third_route(plan, {sides, rows}, {side, n, selector}, hash, until_us) do
    {channel, _raw} = sides[side]
    namers = for {other, {c, _raw}} <- sides, named_in(rows[other], n) == hash, do: c.instance_id
    excluded = [channel.instance_id, Map.get(plan.sources, selector) | namers]

    with %Channel{} = route <- route_except(plan, {:number, n}, excluded, channel, until_us),
         false <- LogEvidence.failed_since?(failed_at({plan.scope, route.instance_id}), now_us()) do
      route
    else
      _none -> nil
    end
  end

  # A header read outside any fetch holds one of the node's fetch slots until it ends; with none
  # free it is not read.
  defp counted_header(route, plan, selector, until_us) do
    if claim_fetch() do
      timeout_ms = max(div(until_us - now_us(), 1_000), 1)
      chain_id = elem(plan.scope, 0)

      read = fn -> exit({:evidence, counted_read(route, chain_id, selector, timeout_ms)}) end
      :erlang.spawn_opt(read, [:monitor])
    end
  end

  defp counted_read(route, chain_id, selector, timeout_ms) do
    hashed_read(route, chain_id, :header, selector, timeout_ms)
  after
    release_fetch()
  end

  # A read still out at the deadline finishes on its own.
  defp collect_headers(reads, outcomes, _until_us) when map_size(reads) == 0, do: outcomes

  defp collect_headers(reads, outcomes, until_us) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(reads, ref) ->
        {{{_side, n, _role} = key, hash}, reads} = Map.pop(reads, ref)
        outcome = header_outcome(read_result(reason), {:number, n}, hash)
        collect_headers(reads, Map.put(outcomes, key, outcome), until_us)
    after
      max(div(until_us - now_us(), 1_000), 0) -> outcomes
    end
  end

  # Requests share a fetch only within one routing scope: the same pin, failover, transport and
  # exclusions.
  defp share(%{opts: %RequestOptions{} = opts}),
    do:
      {opts.provider_override, opts.failover_on_override, opts.transport || :http,
       Enum.sort(opts.exclude_providers || [])}

  defp begin({chain_id, _profile} = scope, selectors, filter, candidates, share, last \\ []) do
    plan = %{
      scope: scope,
      share: share,
      disagreed: false,
      disputed: nil,
      backed: false,
      silent: [],
      candidates: candidates,
      selectors: selectors,
      filter: filter,
      results: %{},
      owners: %{},
      alias: :erlang.alias(),
      closed: :atomics.new(1, signed: false),
      sources: %{},
      proving: %{},
      waited_us: 0
    }

    head = head(chain_id)

    # A fetch that fails partway leaves nothing watched or addressed.
    Enum.reduce(selectors, plan, fn selector, plan ->
      try do
        case cached(scope, selector, filter) do
          {:settled, evidence, source} -> settle(plan, selector, evidence, source)
          :missing -> fetch(plan, selector, filter, head, last)
        end
      rescue
        error ->
          close(plan)
          reraise error, __STACKTRACE__
      end
    end)
  end

  # Only a hash proves which block the cache holds, so a numbered block always reads its header.
  defp cached({chain_id, _profile}, {:hash, hash} = selector, filter) do
    case Cache.get(chain_id, hash) do
      {:verified, block, source} ->
        {:settled, {:verified, block}, source}

      {:header, header, source} ->
        if LogEvidence.names?(selector, header) and not admits?(header, filter),
          do: {:settled, {:ruled_out, header}, source},
          else: :missing

      nil ->
        :missing
    end
  end

  defp cached(_scope, {:number, _number}, _filter), do: :missing

  # An empty bloom excludes every log, but rows the answer returned there still need receipts.
  defp admits?(_header, :all), do: true
  defp admits?(header, filter), do: LogProof.bloom(header, filter) != :ruled_out

  defp put_result(plan, selector, evidence),
    do: %{plan | results: Map.put(plan.results, selector, evidence)}

  defp settle(plan, selector, evidence, source),
    do: %{put_result(plan, selector, evidence) | sources: Map.put(plan.sources, selector, source)}

  # A block another request is already fetching is joined while the fetch is younger than the
  # wait bound; an older one is left to fill the cache without this request waiting on it.
  # Otherwise a new fetch claims the block. The request watches the fetch's owner, so an owner
  # that ends without evidence for it leaves the block late at once.
  defp fetch(plan, selector, filter, head, last \\ []) do
    subscriber = {plan.alias, filter, {self(), plan.closed}}
    identity = {selector, plan.share}

    case owner(plan.scope, identity) do
      {pid, started_us} ->
        if late?(started_us) do
          put_result(plan, selector, {:unverified, :evidence_late})
        else
          send(pid, {:join, subscriber})
          watch(plan, pid, selector)
        end

      nil ->
        if claim_fetch() do
          %{scope: scope, candidates: candidates} = plan
          reads = {spares(selector, head), last}
          pid = spawn(fn -> own(scope, identity, subscriber, candidates, reads) end)
          watch(plan, pid, selector)
        else
          put_result(plan, selector, {:unverified, :evidence_busy})
        end
    end
  end

  defp watch(plan, pid, selector),
    do: %{plan | owners: Map.put(plan.owners, Process.monitor(pid), {selector, pid})}

  defp late?(started_us), do: now_us() - started_us > @wait_ms * 1_000

  # A block numbered above the known head may not exist yet, so its fetch reads one route only.
  defp spares({:number, number}, {:some, height}) when number > height, do: 0
  defp spares(_selector, _head), do: 1

  defp owner(scope, {selector, fetch_scope}) do
    key = {scope, :claim, selector, fetch_scope}

    case :ets.lookup(@table, key) do
      [{^key, pid, started_us} = claim] ->
        if Process.alive?(pid) do
          {pid, started_us}
        else
          :ets.delete_object(@table, claim)
          nil
        end

      [] ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  # One process owns each block's fetch. The route it is reading outlives the requests that wait
  # for it, so a late block still reaches the cache, and it releases its claim and the node's fetch
  # slot exactly once. A claim whose owner died is taken over by the next request that finds it. A
  # process that loses the claim to another hands that one its subscriber and ends with it.
  defp own(scope, {selector, fetch_scope} = identity, subscriber, candidates, reads) do
    claim = {{scope, :claim, selector, fetch_scope}, self(), now_us()}

    if :ets.insert_new(@table, claim) do
      try do
        run(claim, {scope, selector}, subscriber, candidates, reads)
      after
        :ets.delete_object(@table, claim)
      end
    else
      with {pid, _started_us} <- owner(scope, identity) do
        ref = Process.monitor(pid)
        send(pid, {:join, subscriber})

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
        end
      end
    end
  after
    release_fetch()
  end

  defp run(claim, {scope, selector}, subscriber, candidates, reads) do
    {spares, last} = reads
    {channel, rest} = candidates

    fetch = %{
      claim: claim,
      scope: scope,
      chain_id: elem(scope, 0),
      selector: selector,
      subscribers: [subscriber],
      route: nil,
      routes: [],
      spare: [],
      until_us: 0,
      header: nil,
      receipts: nil,
      reads: %{}
    }

    until_us = now_us() + @wait_ms * 1_000
    routes = in_order(scope, routes(channel, rest, scope, selector, until_us), channel)
    # Instances in `last` are read after every other route, in that order.
    routes =
      Enum.reject(routes, &(&1.instance_id in last)) ++
        for(id <- last, r <- routes, r.instance_id == id, do: r)

    case routes do
      [route | spare] ->
        fetch = %{fetch | routes: routes, spare: Enum.take(spare, spares)}
        collect(use_route(fetch, route))

      [] ->
        finish(fetch, {:unverified, :no_evidence_route})
    end
  end

  defp use_route(fetch, route) do
    until_us = now_us() + @route_ms * 1_000
    fetch = %{stop_reads(fetch) | route: route, until_us: until_us, header: nil}
    start_read(fetch, route, :header, fetch.selector)
  end

  # Once the header is in, the fetch waits only for receipts, so a request that joins then needs
  # just the header it missed.
  defp collect(fetch) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(fetch.reads, ref) ->
        {{kind, _pid}, reads} = Map.pop(fetch.reads, ref)

        case read_done(%{fetch | reads: reads}, kind, read_result(reason)) do
          {:continue, fetch} -> collect(fetch)
          {:done, fetch, evidence} -> next_route(fetch, evidence)
        end

      {:named, hash} ->
        collect(early_receipts(fetch, hash))

      {:join, subscriber} ->
        if fetch.header, do: deliver_header(fetch, [subscriber])
        collect(%{fetch | subscribers: [subscriber | fetch.subscribers]})
    after
      max(div(fetch.until_us - now_us(), 1_000), 0) ->
        note_time(fetch)
        next_route(fetch, {:unverified, :evidence_late})
    end
  end

  # A route that fails, runs out of time or returns evidence that does not verify gives way to
  # the spare, if the fetch has one and a request still waits for the block.
  defp next_route(%{spare: [route]} = fetch, {:unverified, _reason} = evidence) do
    note_route(fetch, evidence)
    fetch = take_joins(%{fetch | spare: [], subscribers: unsettled(fetch)})

    if awaited?(fetch) do
      collect(use_route(fetch, route))
    else
      fetch = unclaim(fetch)

      if awaited?(fetch),
        do: collect(use_route(fetch, route)),
        else: finish(fetch, evidence)
    end
  end

  defp next_route(fetch, evidence) do
    note_route(fetch, evidence)
    finish(fetch, evidence)
  end

  # The delivered header already settled the block for a filter its bloom rules out.
  defp unsettled(%{header: nil, subscribers: subscribers}), do: subscribers

  defp unsettled(%{header: header, subscribers: subscribers}),
    do: Enum.filter(subscribers, fn {_alias, filter, _request} -> admits?(header, filter) end)

  # The claim goes before the last look for joins, so a request that joined while the fetch was
  # giving up still gets the spare.
  defp unclaim(fetch) do
    :ets.delete_object(@table, fetch.claim)
    take_joins(fetch)
  end

  defp take_joins(fetch), do: %{fetch | subscribers: queued_joins(fetch.subscribers)}

  defp awaited?(fetch), do: Enum.any?(fetch.subscribers, &waiting?/1)

  # A request that ended without closing its plan has a dead process.
  defp waiting?({_alias, _filter, {pid, closed}}),
    do: :atomics.get(closed, 1) == 0 and Process.alive?(pid)

  # When a route's read failed, or ended after the wait, later fetches in the scope read it last
  # for a while, as `LassoCore.LogEvidence.failed?/2` and `source_order/3` decide. With the header
  # in, the receipts' route is the one that held the fetch up.
  defp note_route(%{header: %{}, receipts: {:joined, _hash}}, _evidence), do: true

  defp note_route(fetch, evidence) do
    in_time? = now_us() - (fetch.until_us - @route_ms * 1_000) <= @wait_ms * 1_000

    route =
      case fetch do
        %{header: %{}, receipts: {:reading, %{route: route}}} -> route
        _header -> fetch.route
      end

    note_read(fetch, route, evidence, in_time?)
  end

  defp note_read(fetch, route, evidence, in_time?) do
    key = {fetch.scope, :failed, route.instance_id}

    case LogEvidence.failed?(evidence, in_time?) do
      true -> :ets.insert(@table, {key, now_us()})
      false -> :ets.delete(@table, key)
      nil -> true
    end
  rescue
    ArgumentError -> false
  end

  # How long a route took for receipts, or that it does not serve them, orders the routes later
  # fetches in the scope ask for receipts, as `LassoCore.LogEvidence.receipts_source/3` decides.
  defp note_time(%{receipts: {:reading, %{route: route, started_us: started_us}}} = fetch) do
    now_us = now_us()

    note =
      LogEvidence.receipts_time(receipts_note(fetch.scope, route), now_us - started_us, now_us)

    note_receipts(fetch, route, note)
  end

  defp note_time(_fetch), do: true

  defp note_receipts(fetch, route, note) do
    :ets.insert(@table, {{fetch.scope, :receipts, route.instance_id}, note})
  rescue
    ArgumentError -> false
  end

  defp receipts_note(scope, route) do
    case :ets.lookup(@table, {scope, :receipts, route.instance_id}) do
      [{_key, note}] -> note
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp receipts_source(%{scope: scope, route: route, routes: routes}) do
    notes =
      for %{instance_id: id} = route <- routes,
          do: {id, receipts_note(scope, route), failed_at({scope, id})}

    id = LogEvidence.receipts_source(notes, route.instance_id, now_us())
    Enum.find(routes, &(&1.instance_id == id))
  end

  defp in_order(scope, routes, answering) do
    failed = for route <- routes, do: {route.instance_id, failed_at({scope, route.instance_id})}
    order = LogEvidence.source_order(failed, answering.instance_id, now_us())
    for id <- order, route <- routes, route.instance_id == id, do: route
  rescue
    ArgumentError -> routes
  end

  defp failed_at({scope, instance_id}) do
    key = {scope, :failed, instance_id}

    case :ets.lookup(@table, key) do
      [{^key, at_us}] -> at_us
      [] -> nil
    end
  end

  # A block the node already holds under the verified header's hash needs no receipts read; it
  # stays credited to the route that named the hash. A header is kept only when nothing is cached
  # under its hash, so repeated reads of one block neither rewrite nor recount it.
  defp read_done(fetch, :header, {:ok, header}) do
    if LogEvidence.names?(fetch.selector, header) do
      fetch = %{fetch | header: header}

      case Cache.get(fetch.chain_id, header.hash) do
        {:verified, block, _supplier} ->
          {:done, fetch, {:verified, block}}

        cached ->
          if cached == nil, do: Cache.put_header(fetch.chain_id, header, fetch.route.instance_id)

          if Enum.any?(fetch.subscribers, fn {_alias, f, _request} -> admits?(header, f) end) do
            deliver_header(fetch, fetch.subscribers)
            need_receipts(fetch, header)
          else
            {:done, fetch, {:header, header}}
          end
      end
    else
      {:done, fetch, {:unverified, :evidence_mismatch}}
    end
  end

  defp read_done(fetch, :header, {:error, reason}), do: {:done, fetch, {:unverified, reason}}

  defp read_done(%{receipts: {:reading, read}} = fetch, :receipts, {:ok, proof}) do
    note_time(fetch)

    if fetch.header,
      do: bind_receipts(fetch, read, proof),
      else: {:continue, %{fetch | receipts: {:read, read, proof}}}
  end

  defp read_done(%{receipts: {:reading, read}} = fetch, :receipts, {:error, reason}),
    do: receipts_failed(fetch, read, reason)

  # A read ahead leaves its block in the cache. When it left none, the fetch reads the receipts.
  defp read_done(%{receipts: {:joined, hash}, header: header} = fetch, :joined, _ended) do
    fetch = %{fetch | receipts: nil}

    case Cache.get(fetch.chain_id, hash) do
      {:verified, block, _source} when header != nil -> {:done, fetch, {:verified, block}}
      {:verified, _block, _source} -> {:continue, fetch}
      _unproven -> {:continue, want_receipts(fetch, hash)}
    end
  end

  # Receipts are read by hash, so an upstream that has moved to another block at that height
  # lacks them instead of answering with the other block's. The header's hash proves them, so any
  # route may give them, and the evidence stays credited to the route that gave the header.
  defp need_receipts(fetch, %{hash: hash}) do
    case fetch.receipts do
      {:reading, %{hash: ^hash}} ->
        {:continue, fetch}

      {:joined, ^hash} ->
        {:continue, fetch}

      {:read, %{hash: ^hash} = read, proof} ->
        bind_receipts(fetch, read, proof)

      {:failed, %{hash: ^hash} = read, reason} ->
        receipts_failed(fetch, read, reason)

      _none_or_other ->
        {:continue, want_receipts(stop_reads(fetch), hash)}
    end
  end

  # Rows that name a block need its receipts whatever its header says, so they are read beside
  # the header unless the node holds the block.
  defp early_receipts(%{header: nil, receipts: nil} = fetch, hash) do
    case Cache.get(fetch.chain_id, hash) do
      {:verified, _block, _source} -> fetch
      _unproven -> want_receipts(fetch, hash)
    end
  end

  defp early_receipts(fetch, _hash), do: fetch

  defp want_receipts(fetch, hash) do
    with [{_key, _number, pid}] <- :ets.lookup(@table, {fetch.chain_id, :ahead, hash}),
         true <- is_pid(pid) and Process.alive?(pid) do
      reads = Map.put(fetch.reads, Process.monitor(pid), {:joined, pid})
      %{fetch | receipts: {:joined, hash}, reads: reads}
    else
      _no_read -> start_receipts(fetch, hash, receipts_source(fetch))
    end
  end

  defp bind_receipts(fetch, read, proof) do
    case LogProof.bind_receipts(fetch.header, proof) do
      {:verified, _block} = evidence ->
        Cache.put_block(fetch.chain_id, evidence, fetch.route.instance_id)
        {:done, fetch, evidence}

      {:unverified, reason} ->
        receipts_failed(fetch, read, reason)
    end
  end

  # A route that refuses receipts altogether is noted, and the next one is asked in its place.
  defp receipts_failed(fetch, %{route: %{instance_id: refuser} = route} = read, :receipts_refused) do
    note_receipts(fetch, route, {:refused, now_us()})

    case receipts_source(fetch) do
      %{instance_id: ^refuser} -> receipts_failed(fetch, read, :evidence_error)
      route -> {:continue, start_receipts(fetch, read.hash, route)}
    end
  end

  # Receipts read early, or from another route than the header's, only save time. When they fail,
  # the header's route is asked for them, unless it has failed already: only a null it gave before
  # it named the block is worth asking again. Nothing counts against a route until a header names
  # the block it was asked for, since the rows may have made that block up.
  defp receipts_failed(fetch, read, failure) do
    evidence = {:unverified, failure}
    fetch = %{fetch | receipts: {:failed, read, failure}}

    cond do
      fetch.header == nil ->
        {:continue, fetch}

      read.route.instance_id != fetch.route.instance_id ->
        note_read(fetch, read.route, evidence, true)
        {:continue, start_receipts(fetch, read.hash, fetch.route)}

      read.early? and failure == :evidence_unavailable ->
        {:continue, start_receipts(fetch, read.hash, fetch.route)}

      true ->
        {:done, fetch, evidence}
    end
  end

  defp start_receipts(fetch, hash, route) do
    note_reading(fetch, hash)
    read = %{hash: hash, route: route, started_us: now_us(), early?: fetch.header == nil}
    start_read(%{fetch | receipts: {:reading, read}}, route, :receipts, {:hash, hash})
  end

  # Keeps `read_ahead/3` from reading a block a check is reading.
  defp note_reading(%{selector: {:number, number}, chain_id: chain_id}, hash) do
    if early?(), do: :ets.insert_new(@table, {{chain_id, :ahead, hash}, number, :on_demand})
  end

  defp note_reading(_fetch, _hash), do: false

  # A read outlasts its route, whose bound stops it, so a route out of time is told apart from
  # one whose read failed.
  defp start_read(fetch, route, kind, selector) do
    {pid, ref} = spawn_read(route, fetch.chain_id, kind, selector, 2 * @route_ms)
    %{fetch | reads: Map.put(fetch.reads, ref, {kind, pid})}
  end

  # Receipts are hashed in the process that read them, so only their root and logs leave it. That
  # process starts with a heap that holds a large block's decoded receipts without growing step by
  # step through repeated collections.
  defp spawn_read(route, chain_id, kind, selector, timeout_ms) do
    :erlang.spawn_opt(
      fn -> exit({:evidence, hashed_read(route, chain_id, kind, selector, timeout_ms)}) end,
      [:monitor | heap(kind)]
    )
  end

  # Each spawned read ends in its own `exit/1`, which hands the result to its monitor. A header the
  # route's upstream sent over `newHeads` is taken in place of a read, unless it sent several at
  # that height.
  defp hashed_read(route, chain_id, :header, {:number, number} = selector, timeout_ms) do
    case for(h <- HeldHeaders.at(chain_id, number), h.instance_id == route.instance_id, do: h) do
      [header] -> {:ok, header}
      _none_or_several -> upstream_read(route, chain_id, :header, selector, timeout_ms)
    end
  end

  defp hashed_read(route, chain_id, kind, selector, timeout_ms),
    do: upstream_read(route, chain_id, kind, selector, timeout_ms)

  defp upstream_read(route, chain_id, kind, selector, timeout_ms) do
    {result, response} = read(route, chain_id, kind, selector, timeout_ms)
    if response, do: Success.release_capacity(response, :log_evidence)

    with {:ok, json} <- result do
      case if(kind == :header,
             do: LogProof.verify_header(json),
             else: LogProof.read_receipts(json)
           ) do
        {:verified, header} -> {:ok, header}
        {:unverified, reason} -> {:error, reason}
        {:ok, _proof} = read -> read
      end
    end
  end

  defp heap(:receipts), do: [min_heap_size: @receipts_heap_words]
  defp heap(:header), do: []

  defp stop_reads(fetch) do
    for {ref, {kind, pid}} <- fetch.reads do
      Process.demonitor(ref, [:flush])
      if kind != :joined, do: Process.exit(pid, :kill)
    end

    ended = match?({kind, _read} when kind in [:reading, :joined], fetch.receipts)
    receipts = if ended, do: nil, else: fetch.receipts
    %{fetch | reads: %{}, receipts: receipts}
  end

  # The claim goes before the evidence does, so a request that needs more than a bare header
  # starts its own fetch instead of joining one that is ending. The evidence reaches every
  # subscriber, including one whose join is still queued.
  defp finish(fetch, evidence) do
    stop_reads(fetch)
    :ets.delete_object(@table, fetch.claim)
    source = fetch.route && fetch.route.instance_id
    deliver(queued_joins(fetch.subscribers), fetch.selector, evidence, source)
  end

  defp queued_joins(subscribers) do
    receive do
      {:join, subscriber} -> queued_joins([subscriber | subscribers])
    after
      0 -> subscribers
    end
  end

  defp deliver_header(fetch, subscribers),
    do: deliver(subscribers, fetch.selector, {:header, fetch.header}, fetch.route.instance_id)

  defp deliver(subscribers, selector, evidence, source) do
    for {alias, _filter, _request} <- subscribers,
        do: send(alias, {alias, selector, evidence, source})

    :ok
  end

  defp read_result({:evidence, value}), do: value
  defp read_result(_crash), do: {:error, :evidence_failed}

  defp read(route, chain_id, kind, selector, timeout_ms) do
    {method, params} = evidence_call(kind, selector)
    metadata = %{chain_id: chain_id, provider_id: route.provider_id, method: method}
    :telemetry.execute(@event ++ [:read], %{count: 1}, metadata)

    opts = %RequestOptions{
      profile: route.profile,
      captured_channel: route,
      transport: route.transport,
      request_origin: :system,
      observation_activity: :log_evidence,
      timeout_ms: timeout_ms,
      request_id: "log-evidence:#{System.unique_integer([:positive, :monotonic])}"
    }

    scope = ExecutionScope.local(self(), now_us() + timeout_ms * 1_000)

    case RequestPipeline.execute_owned(scope, chain_id, method, params, opts) do
      {:ok, %Success{} = response, _ctx} ->
        {decoded(rows(response)), response}

      {:error, error, ctx} ->
        Capacity.release(error, :log_evidence)
        {{:error, error_reason(kind, error, ctx)}, nil}

      _other ->
        {{:error, :evidence_error}, nil}
    end
  end

  # Decoders differ on which value of a repeated key they keep, so an object with one keeps its
  # last value, as JavaScript, Go and Python read it, and is marked by a key no JSON text can
  # spell.
  defp rows(%Success{raw_bytes: bytes}) do
    case :json.decode(bytes, :ok, @decoders) do
      {%{"result" => result}, :ok, _rest} -> {:ok, result}
      _other -> :error
    end
  rescue
    _error -> :error
  end

  @doc false
  def __object_finish__(members, old) do
    object = :maps.from_list(:lists.reverse(members))

    if map_size(object) == length(members),
      do: {object, old},
      else: {Map.put(object, :repeated, true), old}
  end

  defp decoded({:ok, nil}), do: {:error, :evidence_unavailable}
  defp decoded({:ok, value}), do: {:ok, value}
  defp decoded(_unreadable), do: {:error, :unreadable_evidence}

  # Only a read the upstream received and answered or failed counts against it: Lasso's own
  # capacity or byte budget, or a read that never left the node, does not.
  defp error_reason(_kind, %{category: :local_capacity_rejection}, _ctx), do: :evidence_busy

  defp error_reason(kind, error, %{terminal_attempt_fact: fact}) when not is_nil(fact) do
    cond do
      not Evidence.dispatched?(fact) -> :evidence_busy
      kind == :receipts and match?(%{category: c} when c in @refusals, error) -> :receipts_refused
      true -> :evidence_error
    end
  end

  defp error_reason(_kind, _error, _ctx), do: :evidence_busy

  defp evidence_call(:header, {:hash, hash}), do: {"eth_getBlockByHash", [hex(hash), false]}
  defp evidence_call(:header, {:number, n}), do: {"eth_getBlockByNumber", [hex(n), false]}
  defp evidence_call(:receipts, {:hash, hash}), do: {"eth_getBlockReceipts", [hex(hash)]}
  defp evidence_call(:receipts, {:number, n}), do: {"eth_getBlockReceipts", [hex(n)]}

  defp hex(n) when is_integer(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)

  # Evidence already delivered is taken even when no wait is left.
  defp await(plan, until_us) do
    %{alias: alias, owners: owners} = plan

    if LogEvidence.settled?(plan.selectors, plan.results) do
      plan
    else
      receive do
        {^alias, _, _, _} = message ->
          await(take(plan, message), until_us)

        {:DOWN, ref, _, _, _} = ended when is_map_key(owners, ref) ->
          await(take(plan, ended), until_us)
      after
        max(div(until_us - now_us(), 1_000), 0) -> plan
      end
    end
  end

  # An owner that ends leaves its block late unless evidence arrived first or another fetch of
  # the block is still watched.
  defp take(plan, {:DOWN, ref, _type, _pid, _reason}) do
    {{selector, _pid}, owners} = Map.pop(plan.owners, ref)
    plan = %{plan | owners: owners}

    if List.keymember?(Map.values(owners), selector, 0),
      do: plan,
      else: %{plan | results: Map.put_new(plan.results, selector, {:unverified, :evidence_late})}
  end

  # A header settles its block only when it is the requested block and its bloom rules this
  # request's filter out. A failure never replaces evidence that already arrived.
  defp take(plan, {_alias, selector, {:header, header}, source}) do
    if Map.has_key?(plan.results, selector) or Map.has_key?(plan.proving, selector) or
         not LogEvidence.names?(selector, header) or admits?(header, plan.filter),
       do: plan,
       else: settle(plan, selector, {:ruled_out, header}, source)
  end

  defp take(plan, {_alias, selector, {:unverified, _reason} = evidence, _source}),
    do: %{plan | results: Map.put_new(plan.results, selector, evidence)}

  # Proven evidence keeps its block, so a read that ends late never replaces what the answer was
  # judged against.
  defp take(plan, {_alias, selector, evidence, source}) do
    case Map.get(plan.results, selector) do
      {kind, _proof} when kind in [:verified, :ruled_out] -> plan
      _unproven -> settle(plan, selector, evidence, source)
    end
  end

  defp wait_until(plan, ctx, started_us) do
    budget_us = max(@wait_ms * 1_000 - plan.waited_us, 0)
    min(started_us + budget_us, RequestContext.deadline_us(ctx) - @delivery_reserve_us)
  end

  # A block the answer and its evidence disagree about is judged by the receipts of the block the
  # answer names there; a match on the answering operator's own evidence is cross-checked, and a
  # match on others' evidence needs the answering upstream to name each numbered block its rows
  # leave out. While a held answer's blocks are disputed and not disproven, an alternate settles
  # nothing unless it names each of them, by its rows or, where the held answer has none either, by
  # its own header, and is then judged against them; naming another block at any height, it settles
  # nothing.
  defp settle(verdict, %{disputed: nil} = plan, rows, channel, until_us) do
    case disputes(verdict, plan, rows, channel, until_us) do
      {:disputed, blocks} -> dispute(blocks, plan, rows, {channel, until_us})
      {:settled, verdict} -> {named(verdict, plan, rows, channel, until_us), plan}
    end
  end

  defp settle(verdict, %{disputed: disputed} = plan, rows, channel, until_us) do
    if independent?(SiblingLast.operator(channel), [disputed.operator]) and
         names_held?(disputed, plan, rows, channel, until_us) do
      backed = %{plan | selectors: disputed.selectors}

      judged = LogEvidence.judge(backed.selectors, backed.results, backed.filter, rows)

      case omission(judged, backed, rows) do
        {:contradicted, _reason} = refused -> {refused, plan}
        {:unverified, :omitted} = omitted -> {omitted, plan}
        {:unverified, :different_block} -> {{:unverified, :sources_disagree}, plan}
        _unrefuted -> {{:unverified, :sources_disagree}, %{backed | backed: true}}
      end
    else
      case omission(verdict, plan, rows) do
        {:contradicted, _reason} = refused -> {refused, plan}
        _unrefuted -> {{:unverified, :sources_disagree}, plan}
      end
    end
  end

  defp names_held?(disputed, plan, rows, channel, until_us) do
    case LogEvidence.unbacked(disputed.blocks, rows) do
      :other ->
        false

      blocks ->
        route = if names_blocks?(plan, channel), do: channel

        Enum.all?(blocks, fn {n, hash} ->
          n in disputed.silent and compare(plan, {{:number, n}, hash}, route, until_us) == :same
        end)
    end
  end

  # Each disputed block with the hash the answer names there and the instance that named the
  # other one, or the verdict when nothing is disputed.
  defp disputes({:unverified, :different_block} = verdict, plan, rows, _channel, _until_us) do
    case LogEvidence.named_blocks(plan.selectors, plan.results, rows) do
      [] -> {:settled, verdict}
      blocks -> {:disputed, for({s, hash} <- blocks, do: {s, hash, Map.get(plan.sources, s)})}
    end
  end

  defp disputes(:matched, plan, _rows, channel, until_us), do: vouched(plan, channel, until_us)

  defp disputes(verdict, plan, rows, _channel, _until_us),
    do: {:settled, omission(verdict, plan, rows)}

  defp omission(verdict, plan, rows),
    do: LogEvidence.omission(verdict, plan.selectors, plan.results, plan.filter, rows)

  # The answer is judged with each disputed block's evidence read by hash within the same wait,
  # the other side's routes last. Only those receipts can refuse it. Matched or unproven, since a
  # null or a failed read says nothing about a block, it is served unverified once another
  # operator backs its blocks, and otherwise held until an alternate does.
  defp dispute(blocks, plan, rows, {channel, until_us}) do
    others = Enum.uniq(for {_s, _hash, instance} <- blocks, instance != nil, do: instance)
    named = Map.new(blocks, fn {s, hash, _instance} -> {s, {:hash, hash}} end)
    head = head(elem(plan.scope, 0))
    proving = %{plan | selectors: Enum.map(plan.selectors, &Map.get(named, &1, &1))}

    proving =
      named
      |> Map.values()
      |> Enum.uniq()
      |> Enum.reduce(proving, fn selector, proving ->
        case cached(proving.scope, selector, proving.filter) do
          {:settled, evidence, source} -> settle(proving, selector, evidence, source)
          :missing -> fetch(proving, selector, proving.filter, head, others)
        end
      end)
      |> await(until_us)

    {verdict, proving} =
      proving.selectors
      |> LogEvidence.judge(proving.results, proving.filter, rows)
      |> prove_rows(proving, rows, until_us)

    held = %{proving | selectors: plan.selectors}

    disputed = held_disputed(held, blocks, proving, {channel, rows})

    case omission(verdict, proving, rows) do
      {:contradicted, _reason} = refused ->
        {refused, held}

      {:unverified, :omitted} = omitted ->
        {omitted, held}

      {:unverified, :different_block} ->
        {{:unverified, :sources_disagree}, disputed}

      _unrefuted ->
        if backed?(blocks, others, held, {channel, until_us}),
          do: {{:unverified, :sources_disagree}, %{proving | backed: true, disagreed: true}},
          else: {{:unverified, :sources_disagree}, disputed}
    end
  end

  # One header from a known operator that is neither the answering one's nor the other side's
  # backs a block when it names the answer's hash there. A route whose reads failed lately is
  # not asked. The reads start at once.
  defp backed?(blocks, others, held, {channel, until_us}) do
    reads =
      for {{:number, _} = selector, hash, _instance} <- blocks do
        route = other_route(held, {selector, hash}, channel, until_us, others)
        {read(held, route, selector, until_us), selector, hash}
      end

    backed? =
      Enum.all?(reads, fn {read, selector, hash} ->
        read != nil and vouch(read, selector, hash, until_us) == :same
      end)

    # The first block not backed decides, so a read of the other is no longer waited for.
    for {{_pid, ref}, _selector, _hash} <- reads, do: Process.demonitor(ref, [:flush])

    backed?
  end

  defp held_disputed(held, blocks, proving, {channel, rows}) do
    silent =
      for {{:number, n}, _hash} <- LogEvidence.unnamed(held.selectors, held.results, rows), do: n

    disputed = %{
      silent: silent,
      blocks: for({{:number, n}, hash, _instance} <- blocks, do: {n, hash}),
      selectors: proving.selectors,
      operator: SiblingLast.operator(channel)
    }

    %{held | disputed: disputed, disagreed: true}
  end

  # Rows in a block proven only by its bloom need its receipts, which an empty bloom excludes even
  # for a filter that admits every log, so the block is fetched again for every log within the
  # same wait, and keeps its bloom when they do not arrive in time.
  defp prove_rows({:unverified, :bloom_only} = verdict, plan, rows, until_us) do
    if until_us > now_us() do
      proving = for {_selector, {:ruled_out, _}} = entry <- plan.results, into: %{}, do: entry
      plan = %{plan | results: Map.drop(plan.results, Map.keys(proving)), proving: proving}
      plan = proving |> Map.keys() |> Enum.reduce(plan, &fetch(&2, &1, :all, :none))
      plan = await(plan, until_us)

      results =
        Map.merge(proving, plan.results, fn _selector, bloom, found ->
          if match?({:verified, _block}, found), do: found, else: bloom
        end)

      plan = %{plan | results: results, proving: %{}}
      {LogEvidence.judge(plan.selectors, results, plan.filter, rows), plan}
    else
      {verdict, plan}
    end
  end

  defp prove_rows(verdict, plan, _rows, _until_us), do: {verdict, plan}

  # A header read answered with no block is `:absent`: the upstream has not reached it.
  defp compare(plan, {selector, hash}, route, until_us) do
    if until_us > now_us() and match?(%Channel{}, route) do
      case header_at(route, plan, selector, until_us) do
        {:error, :evidence_unavailable} -> :absent
        read -> header_outcome(read, selector, hash)
      end
    else
      :none
    end
  end

  defp header_outcome(read, selector, hash), do: outcome(read_hash(read, selector), hash)

  # The hash of the verified header a read returned for the block `selector` names, or `nil`.
  defp read_hash(read, selector) do
    with {:ok, header} <- read,
         true <- LogEvidence.names?(selector, header) do
      header.hash
    else
      _no_header -> nil
    end
  end

  defp outcome(nil, _hash), do: :none
  defp outcome(hash, hash), do: :same
  defp outcome(_other, _hash), do: :other

  # A match on a numbered block the answering upstream's operator supplied rests on its own word,
  # so it stays unverified (`own_evidence`). One header at that number from another operator, read
  # within the same wait, naming another block disputes it. A route whose reads failed lately is
  # not asked, since every such match would wait on it. The reads for both blocks start at once.
  defp vouched(plan, channel, until_us) do
    read = cross_check(plan, channel, until_us)

    case for {s, hash, %Channel{} = route, :other} <- read, do: {s, hash, route.instance_id} do
      [] -> {:settled, if(read == [], do: :matched, else: {:unverified, :own_evidence})}
      blocks -> {:disputed, blocks}
    end
  end

  # An answer with no row in a numbered block never named that block, so the answering upstream's
  # own header, read within the same wait, must name the evidence's hash; anything else leaves the
  # match unverified (`unnamed`) and served as it is. A route whose reads failed lately is not
  # asked, so a slow header costs the wait once rather than on every empty answer.
  defp named(:matched, plan, rows, channel, until_us) do
    route =
      if names_blocks?(plan, channel) and
           not LogEvidence.failed_since?(failed_at({plan.scope, channel.instance_id}), now_us()),
         do: channel

    outcomes =
      for block <- LogEvidence.unnamed(plan.selectors, plan.results, rows),
          do: compare(plan, block, route, until_us)

    LogEvidence.answer_named(:matched, outcomes)
  end

  defp named(verdict, _plan, _rows, _channel, _until_us), do: verdict

  # For each numbered block the answering upstream's operator supplied, with its evidence's hash,
  # the route of one header from another operator and its outcome, or `:none` without one.
  defp cross_check(plan, channel, until_us) do
    reads =
      for {:number, _number} = selector <- plan.selectors,
          own?(Map.get(plan.sources, selector), channel),
          {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <- [plan.results[selector]] do
        route = other_route(plan, {selector, hash}, channel, until_us, [])
        {read(plan, route, selector, until_us), route, selector, hash}
      end

    for {read, route, selector, hash} <- reads,
        do:
          {selector, hash, route,
           if(read, do: vouch(read, selector, hash, until_us), else: :none)}
  end

  defp read(plan, %Channel{} = route, selector, until_us) do
    if until_us > now_us() and
         not LogEvidence.failed_since?(failed_at({plan.scope, route.instance_id}), now_us()),
       do: counted_header(route, plan, selector, until_us)
  end

  defp read(_plan, nil, _selector, _until_us), do: nil

  # A read still out at the deadline finishes on its own.
  defp vouch({pid, ref}, selector, hash, until_us) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> header_outcome(read_result(reason), selector, hash)
    after
      max(div(until_us - now_us(), 1_000), 0) ->
        Process.demonitor(ref, [:flush])
        :none
    end
  end

  # The first usable route, as `in_order/3` puts them, of a known operator that is neither the
  # answering route's, the evidence source's nor that of an instance in `exclude`. One operator's
  # second endpoint never vouches for its first, and an unknown operator vouches for none.
  defp other_route(plan, {selector, _hash}, channel, until_us, exclude) do
    others =
      for instance <- [Map.get(plan.sources, selector) | exclude], instance != nil, do: instance

    answered = [SiblingLast.operator(channel) | Enum.map(others, &instance_operator/1)]
    {first, rest} = plan.candidates
    routes = routes(first, rest, plan.scope, selector, until_us)

    plan.scope
    |> in_order(routes, channel)
    |> Enum.find(&independent?(SiblingLast.operator(&1), answered))
  end

  defp instance_operator(instance) do
    case Catalog.get_instance(instance) do
      {:ok, config} ->
        SiblingLast.operator(%{template_provider_config: config})

      _unknown ->
        nil
    end
  end

  # Whether a block's evidence is the answering upstream's own: from its operator, an instance the
  # catalog no longer holds, or none at all. An instance's id hashes its URLs, so the answering
  # instance always has the answering operator or none.
  defp own?(instance, channel),
    do: not independent?(instance_operator(instance), [SiblingLast.operator(channel)])

  # Whether an operator is known and none of the `answered` ones, all of which must be known.
  defp independent?(operator, answered),
    do: operator != nil and nil not in answered and operator not in answered

  defp route_except(plan, selector, excluded, answering, until_us) do
    {first, rest} = plan.candidates
    routes = routes(first, rest, plan.scope, selector, until_us)

    plan.scope
    |> in_order(Enum.reject(routes, &(&1.instance_id in excluded)), answering)
    |> List.first()
  end

  # One header read within the answer's remaining wait; one still out then finishes on its own.
  # An error or a late end marks the route as failed, and an answer clears the mark, as for
  # evidence fetches; Lasso's own refusal, one for want of a fetch slot included, a crash or a
  # block the upstream lacks changes nothing.
  defp header_at(route, plan, selector, until_us) do
    result =
      case counted_header(route, plan, selector, until_us) do
        nil -> {:error, :evidence_busy}
        read -> await_header(read, until_us)
      end

    note_header({plan.scope, :failed, route.instance_id}, result)
    result
  end

  defp await_header({pid, ref}, until_us) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> read_result(reason)
    after
      max(div(until_us - now_us(), 1_000), 1) ->
        Process.demonitor(ref, [:flush])
        {:error, :evidence_late}
    end
  end

  defp note_header(key, result) do
    case result do
      {:ok, _json} ->
        :ets.delete(@table, key)

      {:error, reason} when reason in [:evidence_error, :evidence_late] ->
        :ets.insert(@table, {key, now_us()})

      _says_nothing ->
        true
    end
  rescue
    ArgumentError -> false
  end

  defp head(chain_id) do
    case ChainState.consensus_height(chain_id) do
      {:ok, height} -> {:some, height}
      _unknown -> :none
    end
  end

  # The usable routes, one per upstream instance, opening a channel no request has used yet by
  # `until_us`: a system selection of the profile's routes for the block's receipts, or a pinned
  # request's next candidates. The attempt's own route comes last here, on its own transport;
  # `in_order/3` decides the order they are read in.
  defp routes(channel, rest, scope, selector, until_us) do
    {others, answering} = candidates(rest, channel, scope, selector, until_us)

    others
    |> Enum.reject(&(&1.instance_id == channel.instance_id))
    |> Kernel.++(answering)
    |> Enum.filter(&usable?/1)
    |> Enum.uniq_by(& &1.instance_id)
  end

  # One capture narrowed to the providers every evidence method's route allows; the answering
  # route is read only when that capture still holds its instance.
  defp candidates({:select, profile, admission, opts}, channel, {chain_id, _}, selector, until_us) do
    {method, params} = evidence_call(:receipts, selector)
    capture = profile |> Selection.capture(chain_id, admission) |> Selection.route_all(@methods)

    selected =
      Selection.select_channels(
        profile,
        chain_id,
        method,
        opts ++
          [
            captured_selection: capture,
            request_origin: :system,
            include_half_open: false,
            params: params,
            deadline_us: until_us
          ]
      )

    {selected, routed(capture, channel)}
  end

  defp candidates(rest, channel, _scope, _selector, until_us),
    do: {peek(rest, until_us, @lookahead, []), [channel]}

  # Whether the answering route may be asked for a block's header: it serves the method, and the
  # profile's routes let it, unless the request is pinned to its own candidates.
  defp names_blocks?(plan, channel) do
    method = "eth_getBlockByNumber"

    usable?(channel, [method]) and
      case plan.candidates do
        {_first, {:select, profile, admission, _opts}} ->
          capture = Selection.capture(profile, elem(plan.scope, 0), admission)
          routed(Selection.route_all(capture, [method]), channel) != []

        _pinned ->
          true
      end
  end

  defp routed(capture, %Channel{provider_id: id, instance_id: instance} = channel) do
    case Selection.provider(capture, id) do
      {:ok, _snapshot, %{instance_id: ^instance}, _config} -> [channel]
      _other -> []
    end
  end

  defp peek(_source, _until_us, 0, acc), do: Enum.reverse(acc)

  defp peek([%Channel{} = channel | rest], until_us, n, acc),
    do: peek(rest, until_us, n - 1, [channel | acc])

  defp peek(%CandidateCursor{} = cursor, until_us, n, acc) do
    case CandidateCursor.next(%{cursor | deadline_us: until_us}) do
      {:ok, channel, rest} -> peek(rest, until_us, n - 1, [channel | acc])
      _done -> Enum.reverse(acc)
    end
  end

  defp peek(_source, _until_us, _n, acc), do: Enum.reverse(acc)

  # A provider with a declared request budget is never read for evidence, whatever its role,
  # nor one that refuses a method the read needs, by declaration or as learned for system reads.
  defp usable?(%Channel{} = channel, methods \\ @methods) do
    not budgeted?(channel.template_provider_config) and
      Enum.all?(methods, fn method ->
        AdapterFilter.method_supported?(channel, method) and
          Effects.method_refusal(channel, method, Workload.for_request(:system, method)) == nil
      end)
  end

  defp budgeted?(config) when is_map(config),
    do: Map.get(config, :request_budget) != nil

  defp budgeted?(_config), do: false

  defp claim_fetch do
    count = :ets.update_counter(@table, :fetches, {2, 1}, {:fetches, 0})

    if count > @max_fetches do
      release_fetch()
      false
    else
      true
    end
  rescue
    ArgumentError -> false
  end

  defp release_fetch do
    :ets.update_counter(@table, :fetches, {2, -1, 0, 0}, {:fetches, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp emit(verdict, basis, waited_us, walk) do
    {tag, reason} = if verdict == :matched, do: {:matched, :none}, else: verdict

    :telemetry.execute(@event, %{count: 1, wait_us: waited_us}, %{
      chain_id: walk.ctx.chain_id,
      provider_id: walk.channel.provider_id,
      verdict: tag,
      reason: reason,
      basis: basis
    })
  end

  defp now_us, do: System.monotonic_time(:microsecond)
end
