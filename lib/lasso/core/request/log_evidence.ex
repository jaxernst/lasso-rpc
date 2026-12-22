defmodule Lasso.RPC.LogEvidence do
  @moduledoc """
  Checks a covered `eth_getLogs` answer against its blocks' headers and receipts before the
  request accepts it. `LassoCore.LogEvidence` decides coverage and the verdict;
  `Lasso.RPC.LogProof` verifies the evidence.

  When the request sends its first logs attempt, each covered block not cached gets one fetch,
  joined by other requests while younger than `wait_ms/0`. It reads the header, then the receipts
  when a waiting filter's bloom admits the block, unless the node holds the block under that hash.
  On a chain whose last receipts read was at least 256 KB, the receipts of a block at or below the
  known head whose header the node does not hold are read beside the header, and stopped when no
  filter's bloom admits the block. Reads are system reads outside the send budget, on routes a
  system selection returns from the profile's routes for all three evidence methods, in the
  request's admitted scope and under its exclusions, over HTTP unless the request pins a
  transport, or, for a request pinned to a provider, its own next candidates; never on a route
  with a declared request budget or a refusal of an evidence method. Other upstream instances that
  were recently quick go first, then those not yet timed, then the rest by their last time, and
  last a route whose upstream failed the read, as `LassoCore.LogEvidence.source_order/3` decides;
  when every route's last read failed, no second route is read. One route's reads get at most 2 s
  in total, and the time they took is kept per profile and instance. When they fail or their
  evidence does not verify, the fetch reads one more route, except for a numbered block above the
  known head, so a poll for a block that does not exist yet costs one header read.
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
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.{ChainState, Channel, LogProof, RequestContext, RequestOptions}
  alias Lasso.RPC.LogEvidence.Cache
  alias Lasso.RPC.ProviderKnowledge.{Effects, Evidence}
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestPipeline
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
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
  @early_bytes 262_144
  @event [:lasso, :rpc, :log_evidence]
  @methods ["eth_getBlockByNumber", "eth_getBlockByHash", "eth_getBlockReceipts"]
  # Verdicts on which the answer and the evidence disagree without either being shown wrong.
  @disputed [:sources_disagree, :transaction_hash_mismatch]
  # Verdicts on a re-read block that leave the answer unsettled, so the old evidence stays.
  @unsettled [:unconfirmed | @disputed]

  @type plan :: map() | {:uncovered, atom()} | nil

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
  Whether client `eth_getLogs` answers are checked. On unless the `:lasso, :log_evidence`
  application setting is `false`, read per request, so an operator can stop the evidence reads
  on a running node with `Application.put_env(:lasso, :log_evidence, false)`.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:lasso, :log_evidence, true) != false

  @doc """
  Starts the evidence for a client's logs request as it sends its first attempt, unless the
  operator has turned the check off. Any other request, a system read among them, or one
  already started, keeps its plan.
  """
  @spec start(plan(), map()) :: plan()
  def start(
        nil,
        %{
          ctx: %{method: "eth_getLogs", opts: %{request_origin: :client}} = ctx,
          channel: %Channel{} = channel
        } = walk
      ) do
    case enabled?() && LogEvidence.coverage(ctx.params) do
      {:covered, selectors, filter} ->
        candidates = {channel, evidence_routes(ctx, walk.rest)}
        begin({ctx.chain_id, channel.profile}, selectors, filter, candidates)

      {:uncovered, _reason} = uncovered ->
        uncovered

      false ->
        nil
    end
  rescue
    error ->
      Logger.warning("Log evidence not started: #{Exception.message(error)}")
      {:uncovered, :evidence_failed}
  end

  def start(plan, _walk), do: plan

  # Evidence comes from the profile's own routes for every evidence method, in the scope the
  # request was admitted with and under its exclusions, so an upstream that serves no logs can
  # still check them. Reads go over HTTP unless the request pins a transport, and a ranked
  # strategy orders them as load balancing does, since source speed decides the order. A pinned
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

  defp begin({chain_id, _profile} = scope, selectors, filter, candidates) do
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
        :missing -> fetch(plan, selector, filter, head)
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
          reads = {spares(selector, head), early?(scope, selector, head), last}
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

  # Receipts are read beside the header, by the same selector, on a chain whose last receipts
  # read was large, where reading them only after the header costs most: never for a block that
  # may not exist yet, for one whose header the node already holds, or at a height where the
  # node holds a verified block, which the header read most likely names.
  defp early?({chain_id, _profile} = scope, selector, head) do
    known?(selector, head) and Cache.get(scope, selector) == nil and
      not Cache.verified_at?(chain_id, selector) and receipts_bytes(chain_id) >= @early_bytes
  end

  defp known?({:hash, _hash}, _head), do: true
  defp known?({:number, number}, {:some, height}), do: number <= height
  defp known?(_selector, _head), do: false

  defp receipts_bytes(chain_id) do
    case :ets.lookup(@table, {chain_id, :receipts_bytes}) do
      [{_key, bytes}] -> bytes
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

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
    {spares, early, last} = reads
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
      early: early,
      receipts: false,
      reads: %{}
    }

    until_us = now_us() + @wait_ms * 1_000
    {routes, spare?} = by_speed(scope, routes(channel, rest, scope, selector, until_us), channel)
    # Instances in `last` are read after every other route, in that order.
    routes =
      Enum.reject(routes, &(&1.instance_id in last)) ++
        for(id <- last, r <- routes, r.instance_id == id, do: r)

    spares = if spare?, do: spares, else: 0

    case routes do
      [route | spare] -> collect(use_route(%{fetch | spare: Enum.take(spare, spares)}, route))
      [] -> finish(fetch, {:unverified, :no_evidence_route})
    end
  end

  defp use_route(fetch, route) do
    stop_reads(fetch)
    until_us = now_us() + @route_ms * 1_000
    fetch = %{fetch | route: route, until_us: until_us, header: nil, receipts: false, reads: %{}}
    fetch = start_read(fetch, :header, fetch.selector)

    if fetch.early,
      do: start_read(%{fetch | receipts: :early}, :receipts, fetch.selector),
      else: fetch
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
    time_route(fetch, evidence)
    collect(use_route(%{fetch | spare: []}, route))
  end

  defp next_route(fetch, evidence) do
    time_route(fetch, evidence)
    finish(fetch, evidence)
  end

  # How the route's reads ended orders later fetches in the scope, as
  # `LassoCore.LogEvidence.speed/3` and `kept_time/3` decide.
  defp time_route(%{receipts: receipts} = fetch, evidence) do
    ms = div(now_us() - fetch.until_us, 1_000) + @route_ms
    speed = LogEvidence.speed(evidence, receipts in [:side, true], ms)
    key = {fetch.scope, :speed, fetch.route.instance_id}
    now_us = now_us()

    if speed,
      do: :ets.insert(@table, {key, LogEvidence.kept_time(last(key), speed, now_us), now_us})
  rescue
    ArgumentError -> false
  end

  # Independent routes recently quick or not yet timed come first, as `LogEvidence.source_order/3`
  # decides from each route's kept time in the scope, with whether a spare is worth reading.
  defp by_speed(scope, routes, answering) do
    timed = for route <- routes, do: {route.instance_id, last({scope, :speed, route.instance_id})}

    now_us = now_us()
    order = LogEvidence.source_order(timed, answering.instance_id, now_us)

    {for(id <- order, route <- routes, route.instance_id == id, do: route),
     LogEvidence.spare?(timed, now_us)}
  rescue
    ArgumentError -> {routes, true}
  end

  defp last(key) do
    case :ets.lookup(@table, key) do
      [{^key, ms, at_us}] -> {ms, at_us}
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

          if fetch.receipts in [:side, true] do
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

  # Receipts read by number may belong to another block at that height than the header named, so
  # they are read once more by the header's hash before the route counts as failed.
  defp read_done(
         %{receipts: :side, selector: {:number, _}, header: {header, _json}} = fetch,
         :receipts,
         {:unverified, :receipts_root_mismatch}
       ),
       do: {:continue, start_read(%{fetch | receipts: true}, :receipts, {:hash, header.hash})}

  defp read_done(fetch, :receipts, evidence) do
    Cache.put_block(fetch.chain_id, evidence, fetch.route.instance_id)
    {:done, fetch, evidence}
  end

  # Receipts are read by the verified header's hash, so an upstream that has moved to another
  # block at that height lacks them instead of answering with the other block's. Receipts
  # already read beside the header get the header to prove against; when no filter admits the
  # block, the fetch ends with the header and stops that read.
  defp maybe_receipts(fetch, subscribers, header) do
    cond do
      not Enum.any?(subscribers, fn {_alias, f} -> admits?(header, f) end) ->
        fetch

      fetch.receipts == :early ->
        for {_ref, {:receipts, pid}} <- fetch.reads, do: send(pid, {:header, fetch.header})
        %{fetch | receipts: :side}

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

  # Receipts are proven in the process that read them, so only the proven block leaves it. Read
  # beside the header, they wait there for it. That process starts with a heap that holds a large
  # block's decoded receipts without growing step by step through repeated collections.
  defp spawn_read(route, chain_id, kind, selector, timeout_ms, header \\ nil) do
    :erlang.spawn_opt(
      fn ->
        side? = kind == :receipts and is_nil(header)
        {result, response} = read(route, chain_id, kind, selector, timeout_ms)
        if response && !side?, do: Success.release_capacity(response, :log_evidence)
        proof = prove(result, kind, if(side?, do: header(timeout_ms), else: header))
        if response && side?, do: Success.release_capacity(response, :log_evidence)
        exit({:evidence, proof})
      end,
      [:monitor | heap(kind)]
    )
  end

  defp header(timeout_ms) do
    receive do
      {:header, header} -> header
    after
      timeout_ms -> nil
    end
  end

  defp heap(:receipts), do: [min_heap_size: @receipts_heap_words]
  defp heap(:header), do: []

  defp prove({:ok, receipts}, :receipts, {_header, json}),
    do: LogProof.verify_block(json, receipts)

  defp prove({:ok, _receipts}, :receipts, nil), do: {:error, :evidence_late}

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
        if kind == :receipts, do: note_receipts(chain_id, response)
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

  defp note_receipts(chain_id, %Success{raw_bytes: bytes}) do
    :ets.insert(@table, {{chain_id, :receipts_bytes}, IO.iodata_length(bytes)})
  rescue
    ArgumentError -> false
  end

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
  # `by_speed/3` ranks them, except that the replaced block's source and then the answering route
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
          not LogEvidence.vouched?(Cache.vouched(plan.scope, selector), hash, now_us()),
          do: {selector, hash}

    disputed? = fn block -> vouch(plan, block, channel, until_us) == :other end

    if Enum.any?(own, disputed?), do: {:unverified, :sources_disagree}, else: :matched
  end

  defp vouched(verdict, _plan, _channel, _until_us), do: verdict

  # The header comes from the quickest other route whose last read did not fail, in a free fetch
  # slot. An error counts as the route's failed read, as does a late header when the read had at
  # least half the wait, so that a short remaining wait never marks a route failed.
  defp vouch(plan, {selector, hash} = block, channel, until_us) do
    with %Channel{} = route <- other_route(plan, block, channel, until_us),
         true <- until_us > now_us(),
         key = {plan.scope, :speed, route.instance_id},
         true <- LogEvidence.spare?([{route.instance_id, last(key)}], now_us()),
         true <- claim_fetch() do
      full? = until_us - now_us() >= @wait_ms * 500
      read = try(do: header_at(route, plan, selector, until_us), after: release_fetch())
      outcome = named(read, block)
      if outcome == :same, do: Cache.put_vouched(plan.scope, selector, hash, now_us())

      if outcome == :failed and (full? or read != {:error, :evidence_late}),
        do: :ets.insert(@table, {key, :failed, now_us()})

      outcome
    else
      _skipped -> :none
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

  defp compare(plan, {selector, _hash} = block, route, until_us) do
    with true <- until_us > now_us(),
         %Channel{} <- route,
         outcome when outcome in [:same, :other] <-
           named(header_at(route, plan, selector, until_us), block) do
      outcome
    else
      _no_header -> :none
    end
  end

  # Whether a header read names the block or another at its height, or failed: an error from the
  # upstream, a header that does not verify or names another height, or none in time. A null, as
  # from a provider behind, or Lasso's own refusal, is neither.
  defp named({:ok, json}, {selector, hash}) do
    with {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(selector, header) do
      if header.hash == hash, do: :same, else: :other
    else
      _wrong -> :failed
    end
  end

  defp named({:error, :evidence_late}, _block), do: :failed

  defp named({:error, reason}, _block),
    do:
      if(LogEvidence.speed({:unverified, reason}, false, 0) == :failed, do: :failed, else: :none)

  defp confirming_route(plan, block, channel, until_us) do
    if usable?(channel, ["eth_getBlockByNumber"]) do
      channel
    else
      other_route(plan, block, channel, until_us)
    end
  end

  # The quickest usable route, as `by_speed/3` orders them, that is neither the evidence's source
  # nor the answering route.
  defp other_route(plan, {selector, _hash}, channel, until_us) do
    {first, rest} = plan.candidates
    excluded = [Map.get(plan.sources, selector), channel.instance_id]
    routes = routes(first, rest, plan.scope, selector, until_us)

    {routes, _spare} =
      by_speed(plan.scope, Enum.reject(routes, &(&1.instance_id in excluded)), channel)

    List.first(routes)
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
  # `by_speed/3` decides the order they are read in.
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
