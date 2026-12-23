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
  Reads are system reads outside the send budget, on routes a system selection returns from the
  profile's routes for all three evidence methods, in the request's admitted scope and under its
  exclusions, over HTTP unless the request pins a transport, or, for a request pinned to a
  provider, its own next candidates; never on a route with a declared request budget or a refusal
  of an evidence method. Other upstream instances go first in the selection's order, then the
  answering one, and last, for five minutes, a route whose reads failed or ended after the wait,
  as `LassoCore.LogEvidence.source_order/3` decides. One route's reads get at most 2 s in total.
  When they fail or their evidence does not verify, the fetch reads one more route, except for a
  numbered block above the known head, so a poll for a block that does not exist yet costs one
  header read.
  `Lasso.RPC.LogEvidence.Cache` keeps what verifies. A fetch belongs to the request's profile; the
  request that starts it chooses its routes, and others in the profile may join it.

  An answer waits for evidence at most `wait_ms/0` per request, and never past the deadline less
  `delivery_reserve_us/0`. Missing or unreadable evidence leaves it unchanged and unverified.
  Within that wait, rows in a block proven only by its bloom get its receipts from a further
  fetch, and a verdict that rests on one source's block of a numbered height is confirmed by a
  header read now, at any height: from the answering route, or, when that route cannot be used,
  from one that is neither the source nor the answering one. The same hash convicts; another
  hash, or none in time, leaves the answer unverified, and another hash also drops the
  profile's hint at that height. When the evidence there came from the cache through that hint,
  the block is fetched again once, within the same wait, and the answer judged again against
  what verifies; evidence this request fetched is never read again. Only a contradiction rejects
  the answer, which then fails over like a typed head-policy rejection.
  """

  require Logger

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.{LogBlocks, UpstreamAdmission}
  alias Lasso.RPC.{ChainState, Channel, LogProof, RequestContext, RequestOptions}
  alias Lasso.RPC.LogEvidence.Cache
  alias Lasso.RPC.ProviderKnowledge.{Effects, Evidence}
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestPipeline
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.RoutingPlan
  alias Lasso.RPC.Selection
  alias Lasso.RPC.Selection.CandidateCursor
  alias LassoCore.LogEvidence

  @table :lasso_log_evidence
  @wait_ms 500
  @route_ms 2_000
  @delivery_reserve_us 50_000
  @max_fetches 32
  @lookahead 3
  @receipts_heap_words 262_144
  @event [:lasso, :rpc, :log_evidence]
  @methods ["eth_getBlockByNumber", "eth_getBlockByHash", "eth_getBlockReceipts"]
  # Verdicts on which the answer and the evidence disagree without either being shown wrong.
  @disputed [:sources_disagree, :transaction_hash_mismatch]
  # Verdicts on a re-read block that leave the answer unsettled, so the old evidence stays.
  @unsettled [:unconfirmed | @disputed]

  @type plan :: map() | {:uncovered, atom()} | :off | nil

  @spec create_table!() :: atom()
  def create_table! do
    Cache.create_tables!()
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
  end

  @doc "The most an answer waits for evidence, per request."
  @spec wait_ms() :: pos_integer()
  def wait_ms, do: @wait_ms

  @doc "The time before the request deadline that evidence never takes."
  @spec delivery_reserve_us() :: pos_integer()
  def delivery_reserve_us, do: @delivery_reserve_us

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
        begin({ctx.chain_id, channel.profile}, selectors, filter, candidates)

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
      case Success.decode_result(answer) do
        {:ok, rows} ->
          until_us = wait_until(plan, ctx, started_us)
          plan = await(plan, until_us)
          verdict = LogEvidence.judge(plan.selectors, plan.results, plan.filter, rows)
          {verdict, plan} = prove_rows(verdict, plan, rows, until_us)
          confirm(verdict, plan, rows, walk.channel, until_us)

        _unreadable ->
          {{:unverified, :unreadable_answer}, plan}
      end

    waited_us = now_us() - started_us
    answering = walk.channel.instance_id
    finding = LogEvidence.finding(verdict, plan.selectors, plan.results, plan.sources, answering)
    emit(verdict, finding.basis, waited_us, walk)
    {finding, %{plan | waited_us: plan.waited_us + waited_us}}
  rescue
    error ->
      Logger.warning("Log evidence check failed: #{Exception.message(error)}")
      {unverified(:evidence_failed), plan}
  end

  defp verify(plan, _walk), do: {unverified(:unreadable_answer), plan}

  defp unverified(reason), do: LogEvidence.finding({:unverified, reason}, [], %{}, %{}, nil)

  @doc "Stops delivery of evidence the request no longer waits for."
  @spec close(plan()) :: :ok
  def close(%{alias: alias, owners: owners}) when is_reference(alias) do
    :erlang.unalias(alias)
    for {ref, _selector} <- owners, do: Process.demonitor(ref, [:flush])
    :ok
  end

  def close(_plan), do: :ok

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
  the same fetch, cache and route order as a covered answer, with both sides' own upstreams read
  last. `facts.own_source` names, per side, the blocks whose evidence came from that side's own
  upstream. Without `verify_logs: full` every block is `:unproven` and nothing is read.
  """
  @spec prove(
          RequestContext.t(),
          %{lane: {Channel.t(), iodata()}, peer: {Channel.t(), iodata()}},
          map(),
          [{non_neg_integer(), LassoCore.LogCompare.kind()}],
          integer()
        ) :: {:log_proof, map()}
  def prove(ctx, %{lane: {lane, _}, peer: {peer, _}} = sides, criteria, blocks, deadline_us) do
    numbers = for {number, _kind} <- blocks, do: number
    rows = Map.new(sides, fn {side, {_channel, raw}} -> {side, LogBlocks.rows(raw, numbers)} end)
    selectors = Map.new(blocks, fn {number, kind} -> {number, selector(number, kind, rows)} end)
    owners = %{lane: lane.instance_id, peer: peer.instance_id}

    if enabled?() and level(ctx) == "full" do
      candidates = {lane, evidence_routes(ctx, [])}
      selected = Enum.uniq(Map.values(selectors))

      plan =
        {ctx.chain_id, lane.profile}
        |> begin(selected, criteria, candidates, Map.values(owners))
        |> await(deadline_us)

      verdicts =
        Map.new(owners, fn {side, _instance} ->
          {side, for(n <- numbers, do: {n, block_verdict(plan, selectors[n], rows[side], n)})}
        end)

      close(plan)

      own =
        Map.new(owners, fn {side, instance} ->
          {side, for(n <- numbers, plan.sources[selectors[n]] == instance, do: n)}
        end)

      {:log_proof,
       Map.put(confirm(plan, sides, rows, verdicts, selectors, deadline_us), :facts, %{
         own_source: own
       })}
    else
      unproven(blocks)
    end
  rescue
    error ->
      Logger.warning("Log block proof failed: #{Exception.message(error)}")
      unproven(blocks)
  end

  defp unproven(blocks) do
    verdicts = for _block <- blocks, do: :unproven
    {:log_proof, %{lane: verdicts, peer: verdicts, facts: %{own_source: %{lane: [], peer: []}}}}
  end

  defp selector(number, :fork, _rows), do: {:number, number}

  defp selector(number, _kind, rows) do
    hash =
      Enum.find_value([:lane, :peer], fn side ->
        with %{} = by_block <- rows[side],
             [_ | _] = in_block <- Map.get(by_block, number),
             do: LogEvidence.named_hash(in_block),
             else: (_none -> nil)
      end)

    if hash, do: {:hash, hash}, else: {:number, number}
  end

  defp block_verdict(_plan, _selector, :unreadable, _number), do: :unproven

  defp block_verdict(plan, selector, by_block, number) do
    in_block = Map.get(by_block, number, [])
    LogEvidence.proven(selector, Map.get(plan.results, selector), plan.filter, in_block)
  end

  # A side contradicted only on a header's word gets one header read now by number per block,
  # from a source other than the evidence's.
  # A side left out of a block the evidence names is wrong only when a header read now by number
  # names that hash too. Its own upstream answers first, and its word settles it; otherwise one
  # route that neither supplied the evidence nor named the hash in its rows. All reads start at
  # once under the proof's deadline.
  defp confirm(plan, sides, rows, verdicts, selectors, until_us) do
    pending =
      for {side, by} <- verdicts,
          {n, :confirm} <- by,
          {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <- [
            plan.results[selectors[n]]
          ],
          into: %{},
          do:
            {{side, n},
             {hash, witnesses(plan, sides, rows, {side, n, selectors[n]}, hash, until_us)}}

    outcomes =
      pending
      |> Enum.reduce(%{}, fn {key, {hash, routes}}, reads ->
        ask(plan, key, hash, routes, reads, until_us)
      end)
      |> collect(plan, %{}, until_us)

    Map.new(verdicts, fn {side, by} ->
      {side, for({n, verdict} <- by, do: settled(verdict, outcomes[{side, n}] == :same))}
    end)
  end

  defp settled(:confirm, true), do: :contradicted
  defp settled(:confirm, false), do: :unproven
  defp settled(verdict, _confirmed), do: verdict

  defp witnesses(plan, sides, rows, {side, n, selector}, hash, until_us) do
    other = if side == :lane, do: :peer, else: :lane
    {own, _raw} = sides[side]
    {other_channel, _raw} = sides[other]
    {first, rest} = plan.candidates
    named? = named_in(rows[other], n) == hash

    excluded =
      [Map.get(plan.sources, selector), own.instance_id] ++
        if(named?, do: [other_channel.instance_id], else: [])

    others =
      Enum.reject(
        routes(first, rest, plan.scope, selector, until_us),
        &(&1.instance_id in excluded)
      )

    other_route = plan.scope |> in_order(others, first) |> Enum.take(1)

    if usable?(own, ["eth_getBlockByNumber"]), do: [own | other_route], else: other_route
  end

  defp named_in(%{} = by_block, n) do
    case Map.get(by_block, n) do
      [_ | _] = in_block -> LogEvidence.named_hash(in_block)
      _none -> nil
    end
  end

  defp named_in(_unreadable, _n), do: nil

  defp ask(_plan, _key, _hash, [], reads, _until_us), do: reads

  defp ask(plan, {_side, n} = key, hash, [route | rest], reads, until_us) do
    timeout_ms = max(div(until_us - now_us(), 1_000), 1)
    {_pid, ref} = spawn_read(route, elem(plan.scope, 0), :header, {:number, n}, timeout_ms)
    Map.put(reads, ref, {key, hash, rest})
  end

  # A read still out at the deadline finishes on its own.
  defp collect(reads, _plan, outcomes, _until_us) when map_size(reads) == 0, do: outcomes

  defp collect(reads, plan, outcomes, until_us) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(reads, ref) ->
        {{{_side, n} = key, hash, rest}, reads} = Map.pop(reads, ref)

        case header_outcome(read_result(reason), {:number, n}, hash) do
          :none -> collect(ask(plan, key, hash, rest, reads, until_us), plan, outcomes, until_us)
          found -> collect(reads, plan, Map.put(outcomes, key, found), until_us)
        end
    after
      max(div(until_us - now_us(), 1_000), 0) ->
        for {ref, _read} <- reads, do: Process.demonitor(ref, [:flush])
        outcomes
    end
  end

  defp begin({chain_id, _profile} = scope, selectors, filter, candidates, last \\ []) do
    plan = %{
      scope: scope,
      candidates: candidates,
      selectors: selectors,
      filter: filter,
      results: %{},
      owners: %{},
      alias: :erlang.alias(),
      sources: %{},
      proving: %{},
      hinted: [],
      waited_us: 0
    }

    head = head(chain_id)

    Enum.reduce(selectors, plan, fn selector, plan ->
      case cached(scope, selector, filter) do
        {:settled, evidence, source} -> settle(hint(plan, selector), selector, evidence, source)
        :missing -> fetch(plan, selector, filter, head, last)
      end
    end)
  end

  # A numbered block the cache answered was reached through the profile's hint at its height.
  defp hint(plan, {:number, _number} = selector), do: %{plan | hinted: [selector | plan.hinted]}
  defp hint(plan, _selector), do: plan

  defp cached(scope, selector, filter) do
    case Cache.get(scope, selector) do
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
    subscriber = {plan.alias, filter}

    case owner(plan.scope, selector) do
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
          pid = spawn(fn -> own(scope, selector, subscriber, candidates, reads) end)
          watch(plan, pid, selector)
        else
          put_result(plan, selector, {:unverified, :evidence_busy})
        end
    end
  end

  defp watch(plan, pid, selector),
    do: %{plan | owners: Map.put(plan.owners, Process.monitor(pid), selector)}

  defp late?(started_us), do: now_us() - started_us > @wait_ms * 1_000

  # A block numbered above the known head may not exist yet, so its fetch reads one route only.
  defp spares({:number, number}, {:some, height}) when number > height, do: 0
  defp spares(_selector, _head), do: 1

  defp owner(scope, selector) do
    key = {scope, :claim, selector}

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

  # One process owns each block's fetch. It outlives the requests that wait for it, so a late
  # block still reaches the cache, and it releases its claim and the node's fetch slot exactly
  # once. A claim whose owner died is taken over by the next request that finds it. A process
  # that loses the claim to another hands that one its subscriber and ends with it.
  defp own(scope, selector, subscriber, candidates, reads) do
    claim = {{scope, :claim, selector}, self(), now_us()}

    if :ets.insert_new(@table, claim) do
      try do
        run(claim, subscriber, candidates, reads)
      after
        :ets.delete_object(@table, claim)
      end
    else
      with {pid, _started_us} <- owner(scope, selector) do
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

  defp run({{scope, :claim, selector}, _pid, _started_us} = claim, subscriber, candidates, reads) do
    {spares, last} = reads
    {channel, rest} = candidates

    fetch = %{
      claim: claim,
      scope: scope,
      chain_id: elem(scope, 0),
      selector: selector,
      subscribers: [subscriber],
      route: nil,
      spare: [],
      until_us: 0,
      header: nil,
      receipts: false,
      reads: %{}
    }

    until_us = now_us() + @wait_ms * 1_000
    routes = in_order(scope, routes(channel, rest, scope, selector, until_us), channel)
    # Instances in `last` are read after every other route, in that order.
    routes =
      Enum.reject(routes, &(&1.instance_id in last)) ++
        for(id <- last, r <- routes, r.instance_id == id, do: r)

    case routes do
      [route | spare] -> collect(use_route(%{fetch | spare: Enum.take(spare, spares)}, route))
      [] -> finish(fetch, {:unverified, :no_evidence_route})
    end
  end

  defp use_route(fetch, route) do
    stop_reads(fetch)
    until_us = now_us() + @route_ms * 1_000
    fetch = %{fetch | route: route, until_us: until_us, header: nil, receipts: false, reads: %{}}
    start_read(fetch, :header, fetch.selector)
  end

  defp collect(fetch) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(fetch.reads, ref) ->
        {{kind, _pid}, reads} = Map.pop(fetch.reads, ref)

        case read_done(%{fetch | reads: reads}, kind, read_result(reason)) do
          {:continue, fetch} -> collect(fetch)
          {:done, fetch, evidence} -> next_route(fetch, evidence)
        end

      {:join, subscriber} ->
        fetch = %{fetch | subscribers: [subscriber | fetch.subscribers]}

        case fetch.header do
          {header, _json} ->
            deliver([subscriber], fetch.selector, {:header, header}, fetch.route.instance_id)
            collect(maybe_receipts(fetch, [subscriber], header))

          nil ->
            collect(fetch)
        end
    after
      max(div(fetch.until_us - now_us(), 1_000), 0) ->
        next_route(fetch, {:unverified, :evidence_late})
    end
  end

  # A route that fails, runs out of time or returns evidence that does not verify gives way to
  # the spare, if the fetch has one.
  defp next_route(%{spare: [route]} = fetch, {:unverified, _reason} = evidence) do
    note_route(fetch, evidence)
    collect(use_route(%{fetch | spare: []}, route))
  end

  defp next_route(fetch, evidence) do
    note_route(fetch, evidence)
    finish(fetch, evidence)
  end

  # When the route's reads failed, or ended after the wait, later fetches in the scope read it
  # last for a while, as `LassoCore.LogEvidence.failed?/2` and `source_order/3` decide.
  defp note_route(fetch, evidence) do
    in_time? = now_us() - (fetch.until_us - @route_ms * 1_000) <= @wait_ms * 1_000
    key = {fetch.scope, :failed, fetch.route.instance_id}

    case LogEvidence.failed?(evidence, in_time?) do
      true -> :ets.insert(@table, {key, now_us()})
      false -> :ets.delete(@table, key)
      nil -> true
    end
  rescue
    ArgumentError -> false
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
  # stays credited to the route that named the hash.
  defp read_done(fetch, :header, {:ok, json}) do
    with {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(fetch.selector, header) do
      Cache.put_header(fetch.scope, fetch.selector, header, fetch.route.instance_id)
      fetch = %{fetch | header: {header, json}}

      case Cache.get(fetch.scope, {:hash, header.hash}) do
        {:verified, block, _supplier} ->
          {:done, fetch, {:verified, block}}

        _header ->
          fetch = maybe_receipts(fetch, fetch.subscribers, header)

          if fetch.receipts do
            deliver(fetch.subscribers, fetch.selector, {:header, header}, fetch.route.instance_id)
            {:continue, fetch}
          else
            {:done, fetch, {:header, header}}
          end
      end
    else
      false -> {:done, fetch, {:unverified, :evidence_mismatch}}
      {:unverified, reason} -> {:done, fetch, {:unverified, reason}}
    end
  end

  defp read_done(fetch, _kind, {:error, reason}), do: {:done, fetch, {:unverified, reason}}

  defp read_done(fetch, :receipts, evidence) do
    Cache.put_block(fetch.chain_id, evidence, fetch.route.instance_id)
    {:done, fetch, evidence}
  end

  # Receipts are read by the verified header's hash, so an upstream that has moved to another
  # block at that height lacks them instead of answering with the other block's.
  defp maybe_receipts(fetch, subscribers, header) do
    cond do
      not Enum.any?(subscribers, fn {_alias, f} -> admits?(header, f) end) ->
        fetch

      fetch.receipts ->
        fetch

      true ->
        start_read(%{fetch | receipts: true}, :receipts, {:hash, header.hash})
    end
  end

  # A read outlasts its route, whose bound stops it, so a route out of time is told apart from
  # one whose read failed.
  defp start_read(fetch, kind, selector) do
    timeout_ms = 2 * @route_ms
    {pid, ref} = spawn_read(fetch.route, fetch.chain_id, kind, selector, timeout_ms, fetch.header)
    %{fetch | reads: Map.put(fetch.reads, ref, {kind, pid})}
  end

  # Receipts are proven in the process that read them, so only the proven block leaves it. That
  # process starts with a heap that holds a large block's decoded receipts without growing step by
  # step through repeated collections.
  defp spawn_read(route, chain_id, kind, selector, timeout_ms, header \\ nil) do
    :erlang.spawn_opt(
      fn ->
        {result, response} = read(route, chain_id, kind, selector, timeout_ms)
        if response, do: Success.release_capacity(response, :log_evidence)
        exit({:evidence, prove(result, kind, header)})
      end,
      [:monitor | heap(kind)]
    )
  end

  defp heap(:receipts), do: [min_heap_size: @receipts_heap_words]
  defp heap(:header), do: []

  defp prove({:ok, receipts}, :receipts, {_header, json}),
    do: LogProof.verify_block(json, receipts)

  defp prove(result, _kind, _header), do: result

  defp stop_reads(%{reads: reads}) do
    for {ref, {_kind, pid}} <- reads do
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end

    :ok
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

  defp deliver(subscribers, selector, evidence, source) do
    for {alias, _filter} <- subscribers, do: send(alias, {alias, selector, evidence, source})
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
        {decoded(Success.decode_result(response)), response}

      {:error, error, ctx} ->
        Capacity.release(error, :log_evidence)
        {{:error, error_reason(error, ctx)}, nil}

      _other ->
        {{:error, :evidence_error}, nil}
    end
  end

  defp decoded({:ok, nil}), do: {:error, :evidence_unavailable}
  defp decoded({:ok, value}), do: {:ok, value}
  defp decoded(_unreadable), do: {:error, :unreadable_evidence}

  # Only a read the upstream received and answered or failed counts against it: Lasso's own
  # capacity or byte budget, or a read that never left the node, does not.
  defp error_reason(%{category: :local_capacity_rejection}, _ctx), do: :evidence_busy

  defp error_reason(_error, %{terminal_attempt_fact: fact}) when not is_nil(fact) do
    if Evidence.dispatched?(fact), do: :evidence_error, else: :evidence_busy
  end

  defp error_reason(_error, _ctx), do: :evidence_busy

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
    {selector, owners} = Map.pop(plan.owners, ref)
    plan = %{plan | owners: owners}

    if selector in Map.values(owners),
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

  defp confirm(verdict, plan, rows, channel, until_us) do
    case LogEvidence.to_confirm(verdict, plan.selectors, plan.results, plan.filter, rows) do
      [] ->
        {vouched(verdict, plan, channel, until_us), plan}

      blocks ->
        outcomes =
          Enum.map(blocks, fn {selector, _hash} = block ->
            {selector, recheck(plan, block, channel, until_us)}
          end)

        verdict = LogEvidence.confirmed(verdict, Enum.map(outcomes, &elem(&1, 1)))
        stale = for {selector, :other} <- outcomes, selector in plan.hinted, do: selector
        reread(verdict, plan, stale, rows, channel, until_us)
    end
  end

  # Evidence the profile's hint led to, at a height where a header read now names another hash,
  # is read again once per request and block within the same wait, and the answer judged again
  # against it, through `prove_rows/4` and `confirm/5`. Routes are read, the spare too, as
  # `in_order/3` puts them, except that the replaced block's source and then the answering route
  # come last: both already named that block, and the answering route's own block never judges its
  # answer here, since it would only repeat itself. The new evidence stays only when it settles the
  # answer. Without another source's proven evidence in time, or when the answer disagrees with
  # that too, the old evidence and verdict stay, so the source just read can still answer and be
  # judged against a block it did not supply.
  defp reread(verdict, plan, [], _rows, _channel, _until_us), do: {verdict, plan}

  defp reread(verdict, plan, stale, rows, channel, until_us) do
    plan = %{plan | hinted: plan.hinted -- stale}

    if until_us > now_us() do
      kept = {Map.take(plan.results, stale), Map.take(plan.sources, stale)}
      head = head(elem(plan.scope, 0))
      {first, rest} = plan.candidates

      plan =
        stale
        |> Enum.reduce(
          %{
            plan
            | results: Map.drop(plan.results, stale),
              sources: Map.drop(plan.sources, stale),
              candidates: {channel, rest}
          },
          &fetch(&2, &1, plan.filter, head, Enum.uniq([plan.sources[&1], channel.instance_id]))
        )
        |> await(until_us)

      fresh = Enum.filter(stale, &proven_by_another?(plan, &1, channel.instance_id))
      plan = restore(%{plan | candidates: {first, rest}}, stale -- fresh, kept)

      if fresh == [] do
        {verdict, plan}
      else
        again = LogEvidence.judge(plan.selectors, plan.results, plan.filter, rows)
        {again, plan} = prove_rows(again, plan, rows, until_us)

        case confirm(again, plan, rows, channel, until_us) do
          {{:unverified, reason}, plan} when reason in @unsettled ->
            {verdict, restore(plan, stale, kept)}

          settled ->
            settled
        end
      end
    else
      {verdict, plan}
    end
  end

  defp proven_by_another?(plan, selector, answering) do
    case Map.get(plan.results, selector) do
      {kind, _proof} when kind in [:verified, :ruled_out] ->
        Map.get(plan.sources, selector) != answering

      _unproven ->
        false
    end
  end

  defp restore(plan, selectors, {results, sources}) do
    %{
      plan
      | results: Map.merge(plan.results, Map.take(results, selectors)),
        sources: Map.merge(Map.drop(plan.sources, selectors), Map.take(sources, selectors))
    }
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

      fetched = for {s, {:verified, _}} <- plan.results, is_map_key(proving, s), do: s
      plan = %{plan | results: results, proving: %{}, hinted: plan.hinted -- fetched}
      {LogEvidence.judge(plan.selectors, results, plan.filter, rows), plan}
    else
      {verdict, plan}
    end
  end

  defp prove_rows(verdict, plan, _rows, _until_us), do: {verdict, plan}

  # A match on a block the profile's hint supplied from the answering route rests on that route's
  # word alone, so one header from another route within the same wait must not name another hash.
  # One that does holds the answer as disputed, with the evidence, its source and the hint kept, so
  # only a match on another source's evidence replaces it.
  defp vouched(:matched, plan, channel, until_us) do
    own =
      for selector <- plan.hinted,
          Map.get(plan.sources, selector) == channel.instance_id,
          {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <-
            [Map.get(plan.results, selector)],
          do: {selector, hash}

    disputed? = &(vouch(plan, &1, channel, until_us) == :other)
    if Enum.any?(own, disputed?), do: {:unverified, :sources_disagree}, else: :matched
  end

  defp vouched(verdict, _plan, _channel, _until_us), do: verdict

  # One header per profile, height and hash every five seconds: the request that asks records
  # `:none` before it reads and the outcome after, and every other request takes what is recorded.
  # A header that arrives is always recorded, but `:none` only by a request with at least half the
  # wait, so one left without time to hear the header cannot stand for others.
  defp vouch(plan, {selector, hash} = block, channel, until_us) do
    with true <- until_us > now_us(),
         nil <- LogEvidence.vouched(Cache.vouched(plan.scope, selector), hash, now_us()) do
      full? = until_us - now_us() >= @wait_ms * 500
      if full?, do: Cache.put_vouched(plan.scope, selector, {hash, :none, now_us()})
      outcome = compare(plan, block, other_route(plan, block, channel, until_us), until_us)

      if full? or outcome != :none,
        do: Cache.put_vouched(plan.scope, selector, {hash, outcome, now_us()})

      outcome
    end
  end

  # One header read now, from the answering route, or when it cannot be used from another. A header
  # naming another hash never becomes the profile's hint, and drops the one at its height.
  defp recheck(plan, {{:number, number}, _hash} = block, channel, until_us) do
    with :other <-
           compare(plan, block, confirming_route(plan, block, channel, until_us), until_us) do
      Cache.drop_hint(plan.scope, number)
      :other
    end
  end

  defp compare(plan, {selector, hash}, route, until_us) do
    with true <- until_us > now_us(),
         %Channel{} <- route do
      header_outcome(header_at(route, plan, selector, until_us), selector, hash)
    else
      _no_header -> :none
    end
  end

  defp header_outcome(read, selector, hash) do
    with {:ok, json} <- read,
         {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(selector, header) do
      if header.hash == hash, do: :same, else: :other
    else
      _no_header -> :none
    end
  end

  defp confirming_route(plan, block, channel, until_us) do
    if usable?(channel, ["eth_getBlockByNumber"]) do
      channel
    else
      other_route(plan, block, channel, until_us)
    end
  end

  # The first usable route, as `in_order/3` puts them, that is neither the evidence's source nor
  # the answering route.
  defp other_route(plan, {selector, _hash}, channel, until_us) do
    {first, rest} = plan.candidates
    excluded = [Map.get(plan.sources, selector), channel.instance_id]
    routes = routes(first, rest, plan.scope, selector, until_us)

    plan.scope
    |> in_order(Enum.reject(routes, &(&1.instance_id in excluded)), channel)
    |> List.first()
  end

  # One header read within the answer's remaining wait; one still out then finishes on its own.
  defp header_at(route, plan, selector, until_us) do
    timeout_ms = max(div(until_us - now_us(), 1_000), 1)
    {pid, ref} = spawn_read(route, elem(plan.scope, 0), :header, selector, timeout_ms)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> read_result(reason)
    after
      timeout_ms ->
        Process.demonitor(ref, [:flush])
        {:error, :evidence_late}
    end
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
    not UpstreamAdmission.declared?(channel.template_provider_config) and
      Enum.all?(methods, fn method ->
        AdapterFilter.method_supported?(channel, method) and
          Effects.method_refusal(channel, method, Workload.for_request(:system, method)) == nil
      end)
  end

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
