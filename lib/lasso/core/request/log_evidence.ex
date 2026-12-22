defmodule Lasso.RPC.LogEvidence do
  @moduledoc """
  Checks a covered `eth_getLogs` answer against its blocks' headers and receipts before the
  request accepts it. `LassoCore.LogEvidence` decides coverage and the verdict;
  `Lasso.RPC.LogProof` verifies the evidence.

  When the request sends its first logs attempt, each covered block not cached and not above the
  known head gets one fetch, joined by other requests while younger than `wait_ms/0`. It reads
  the header, then the receipts when a waiting filter's bloom admits the block or an answer has
  rows, unless the node holds the block under that hash. Reads are system reads pinned to the
  request's next candidates, other upstream instances first, never to a route with a declared
  request budget or a refusal of an evidence method, each with its method's ordinary timeout and
  outside the send budget. A second route is read only when the first fails or its evidence does
  not verify. `Lasso.RPC.LogEvidence.Cache` keeps what verifies. A fetch belongs to the request's
  profile, but pins and exclusions do not scope it.

  An answer waits for evidence at most `wait_ms/0` per request, and never past the deadline less
  `delivery_reserve_us/0`. Missing or unreadable evidence leaves it unchanged and unverified.
  Rows in a block proven only by its bloom get its receipts within that wait. Logs missing from
  a numbered block the answer has no rows in, and rows naming another block at a settled height,
  convict only once a header read during the request confirms the evidence's hash; each header
  it verifies replaces the profile's hint. Only a contradiction rejects the answer, which then
  fails over like a typed head-policy rejection.
  """

  require Logger

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.{ChainState, Channel, LogProof, RequestContext, RequestOptions}
  alias Lasso.RPC.LogEvidence.Cache
  alias Lasso.RPC.ProviderKnowledge.Effects
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestPipeline
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.CandidateCursor
  alias LassoCore.LogEvidence

  @table :lasso_log_evidence
  @wait_ms 500
  @delivery_reserve_us 50_000
  @max_fetches 32
  @lookahead 3
  @event [:lasso, :rpc, :log_evidence]
  @methods ["eth_getBlockByNumber", "eth_getBlockByHash", "eth_getBlockReceipts"]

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
        begin({ctx.chain_id, channel.profile}, selectors, filter, {channel, walk.rest})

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
          plan = drain(plan)
          if rows != [], do: request_receipts(plan)
          until_us = wait_until(plan, ctx, started_us)
          plan = await(plan, until_us)
          head = head(ctx.chain_id)
          verdict = LogEvidence.judge(plan.selectors, plan.results, plan.filter, rows, head)
          {verdict, plan} = prove_rows(verdict, plan, rows, head, until_us)
          {confirm(verdict, plan, rows, head, walk.channel, until_us), plan}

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
  def close(%{alias: alias}) when is_reference(alias) do
    :erlang.unalias(alias)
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
      fetchers: %{},
      alias: :erlang.alias(),
      sources: %{},
      proving: %{},
      waited_us: 0
    }

    head = head(chain_id)
    Enum.reduce(selectors, plan, &prepare(&2, &1, head))
  end

  # A numbered block above the known head does not exist yet, so a poll for it reads nothing.
  defp prepare(plan, selector, head) do
    with false <- beyond_head?(selector, head),
         {:settled, evidence, source} <- cached(plan.scope, selector, plan.filter) do
      settle(plan, selector, evidence, source)
    else
      true -> put_result(plan, selector, {:unverified, :beyond_head})
      :missing -> fetch(plan, selector)
    end
  end

  defp beyond_head?({:number, number}, {:some, height}), do: number > height
  defp beyond_head?(_selector, _head), do: false

  defp cached(scope, selector, filter) do
    case Cache.get(scope, selector) do
      {:verified, block, source} ->
        {:settled, {:verified, block}, source}

      {:header, header, source} ->
        if LogEvidence.names?(selector, header) and LogProof.bloom(header, filter) == :ruled_out,
          do: {:settled, {:ruled_out, header}, source},
          else: :missing

      nil ->
        :missing
    end
  end

  defp put_result(plan, selector, evidence),
    do: %{plan | results: Map.put(plan.results, selector, evidence)}

  defp settle(plan, selector, evidence, source),
    do: %{put_result(plan, selector, evidence) | sources: Map.put(plan.sources, selector, source)}

  # A block another request is already fetching is joined while the fetch is younger than the
  # wait bound; an older one is left to fill the cache without this request waiting on it.
  # Otherwise a new fetch claims the block.
  defp fetch(plan, selector, filter \\ nil) do
    %{scope: scope, candidates: candidates} = plan
    subscriber = {plan.alias, filter || plan.filter}

    case owner(scope, selector) do
      {pid, started_us} ->
        if late?(started_us) do
          put_result(plan, selector, {:unverified, :evidence_late})
        else
          send(pid, {:join, subscriber})
          joined(plan, scope, selector, pid, elem(subscriber, 1))
        end

      nil ->
        if claim_fetch() do
          pid = spawn(fn -> own(scope, selector, subscriber, candidates) end)
          %{plan | fetchers: Map.put(plan.fetchers, selector, pid)}
        else
          put_result(plan, selector, {:unverified, :evidence_busy})
        end
    end
  end

  defp late?(started_us), do: now_us() - started_us > @wait_ms * 1_000

  # A fetch that finished between the claim lookup and the join has already cached its block.
  defp joined(plan, scope, selector, pid, filter) do
    plan = %{plan | fetchers: Map.put(plan.fetchers, selector, pid)}

    case cached(scope, selector, filter) do
      {:settled, evidence, source} -> settle(plan, selector, evidence, source)
      :missing -> plan
    end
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
  # once. A claim whose owner died is taken over by the next request that finds it.
  defp own(scope, selector, subscriber, candidates) do
    claim = {{scope, :claim, selector}, self(), now_us()}

    if :ets.insert_new(@table, claim) do
      try do
        run(scope, selector, subscriber, candidates)
      after
        :ets.delete_object(@table, claim)
      end
    else
      case owner(scope, selector) do
        {pid, started_us} ->
          if late?(started_us),
            do: deliver([subscriber], selector, {:unverified, :evidence_late}),
            else: send(pid, {:join, subscriber})

        nil ->
          deliver([subscriber], selector, {:unverified, :evidence_busy})
      end
    end
  after
    release_fetch()
  end

  # The fetch reads from the first of its routes, and from the second only when the first lacks
  # the block, fails or returns evidence that does not verify: at most two sources a block.
  defp run(scope, selector, subscriber, {channel, rest}) do
    fetch = %{scope: scope, selector: selector, subscribers: [subscriber], reads: %{}}

    case routes(channel, rest, now_us() + @wait_ms * 1_000) do
      [route | spare] ->
        fetch
        |> Map.merge(%{chain_id: elem(scope, 0), spare: Enum.take(spare, 1)})
        |> use_route(route)
        |> collect()

      [] ->
        finish(fetch, {:unverified, :no_evidence_route})
    end
  end

  # Each read has its method's ordinary timeout, and the route its header and receipts reads'.
  defp use_route(fetch, route) do
    stop_reads(fetch)
    bound_ms = timeout_ms(:header, fetch.selector) + timeout_ms(:receipts, fetch.selector)

    fetch =
      Map.merge(fetch, %{
        route: route,
        header: nil,
        receipts: :idle,
        reads: %{},
        until_us: now_us() + (bound_ms + 1_000) * 1_000
      })

    deliver(fetch.subscribers, fetch.selector, {:route, route.instance_id})
    start_read(fetch, :header)
  end

  defp collect(fetch) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(fetch.reads, ref) ->
        {{kind, _pid}, reads} = Map.pop(fetch.reads, ref)

        case read_done(%{fetch | reads: reads}, kind, read_result(reason)) do
          {:continue, fetch} ->
            collect(fetch)

          {:done, %{spare: [route]} = fetch, {:unverified, _reason}} ->
            collect(use_route(%{fetch | spare: []}, route))

          {:done, fetch, evidence} ->
            finish(fetch, evidence)
        end

      {:join, subscriber} ->
        deliver([subscriber], fetch.selector, {:route, fetch.route.instance_id})
        fetch = %{fetch | subscribers: [subscriber | fetch.subscribers]}

        case fetch.header do
          {header, _json} ->
            deliver([subscriber], fetch.selector, {:header, header})
            collect(maybe_receipts(fetch, [subscriber], header))

          nil ->
            collect(fetch)
        end

      :receipts_now ->
        collect(start_receipts(fetch))
    after
      max(div(fetch.until_us - now_us(), 1_000), 0) ->
        finish(fetch, {:unverified, :evidence_late})
    end
  end

  # A block the node already holds under the verified header's hash needs no receipts read; it
  # stays credited to the route that named the hash.
  defp read_done(fetch, :header, {:ok, json}) do
    with {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(fetch.selector, header) do
      Cache.put_header(fetch.scope, fetch.selector, header, fetch.route.instance_id)
      deliver(fetch.subscribers, fetch.selector, {:header, header})
      fetch = %{fetch | header: {header, json}}

      case Cache.get(fetch.scope, {:hash, header.hash}) do
        {:verified, block, _supplier} -> {:done, fetch, {:verified, block}}
        _header -> receipts_done(maybe_receipts(fetch, fetch.subscribers, header), json)
      end
    else
      false -> {:done, fetch, {:unverified, :evidence_mismatch}}
      {:unverified, reason} -> {:done, fetch, {:unverified, reason}}
    end
  end

  defp read_done(fetch, :header, {:error, reason}), do: {:done, fetch, {:unverified, reason}}

  defp read_done(fetch, :receipts, {:ok, receipts}) do
    case fetch.header do
      {_header, json} -> block(fetch, json, receipts)
      nil -> {:continue, %{fetch | receipts: {:read, receipts}}}
    end
  end

  defp read_done(fetch, :receipts, {:error, reason}), do: {:done, fetch, {:unverified, reason}}

  defp receipts_done(fetch, json) do
    case fetch.receipts do
      :idle -> {:done, fetch, nil}
      {:read, receipts} -> block(fetch, json, receipts)
      :running -> {:continue, fetch}
    end
  end

  defp block(fetch, json, receipts) do
    evidence = LogProof.verify_block(json, receipts)
    Cache.put_block(fetch.chain_id, evidence, fetch.route.instance_id)
    {:done, fetch, evidence}
  end

  defp maybe_receipts(fetch, subscribers, header) do
    if Enum.any?(subscribers, fn {_alias, filter} ->
         LogProof.bloom(header, filter) != :ruled_out
       end),
       do: start_receipts(fetch),
       else: fetch
  end

  defp start_receipts(%{receipts: :idle} = fetch),
    do: start_read(%{fetch | receipts: :running}, :receipts)

  defp start_receipts(fetch), do: fetch

  defp start_read(%{selector: selector} = fetch, kind) do
    timeout_ms = timeout_ms(kind, selector)
    {pid, ref} = spawn_read(fetch.route, fetch.chain_id, kind, selector, timeout_ms)
    %{fetch | reads: Map.put(fetch.reads, ref, {kind, pid})}
  end

  defp spawn_read(route, chain_id, kind, selector, timeout_ms) do
    spawn_monitor(fn -> exit({:evidence, read(route, chain_id, kind, selector, timeout_ms)}) end)
  end

  defp stop_reads(%{reads: reads}) do
    for {ref, {_kind, pid}} <- reads do
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end

    :ok
  end

  # The final evidence reaches every subscriber, including one whose join is still queued. A
  # fetch that ended on a header alone gives a late joiner that header.
  defp finish(fetch, evidence) do
    stop_reads(fetch)
    if evidence, do: deliver(fetch.subscribers, fetch.selector, evidence)

    late =
      case {evidence, Map.get(fetch, :header)} do
        {nil, {header, _json}} -> {:header, header}
        _final -> evidence
      end

    late_joins(fetch.selector, late)
  end

  defp late_joins(selector, evidence) do
    receive do
      {:join, subscriber} ->
        if evidence, do: deliver([subscriber], selector, evidence)
        late_joins(selector, evidence)
    after
      0 -> :ok
    end
  end

  defp deliver(subscribers, selector, evidence),
    do: for({alias, _filter} <- subscribers, do: send(alias, {alias, selector, evidence}))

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
        decoded = Success.decode_result(response)
        Success.release_capacity(response, :log_evidence)

        case decoded do
          {:ok, nil} -> {:error, :evidence_unavailable}
          {:ok, value} -> {:ok, value}
          _unreadable -> {:error, :unreadable_evidence}
        end

      {:error, error, _ctx} ->
        Capacity.release(error, :log_evidence)
        {:error, :evidence_error}

      _other ->
        {:error, :evidence_error}
    end
  end

  defp evidence_call(:header, {:hash, hash}), do: {"eth_getBlockByHash", [hex(hash), false]}
  defp evidence_call(:header, {:number, n}), do: {"eth_getBlockByNumber", [hex(n), false]}
  defp evidence_call(:receipts, {:hash, hash}), do: {"eth_getBlockReceipts", [hex(hash)]}
  defp evidence_call(:receipts, {:number, n}), do: {"eth_getBlockReceipts", [hex(n)]}

  defp hex(n) when is_integer(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)

  defp timeout_ms(kind, selector),
    do: kind |> evidence_call(selector) |> elem(0) |> MethodPolicy.timeout_for()

  # An answer with rows needs receipts even while a header is still out. A fetch whose header
  # already admitted the block is reading them, so the message changes nothing there.
  defp request_receipts(plan) do
    for {selector, pid} <- plan.fetchers,
        not Map.has_key?(plan.results, selector),
        do: send(pid, :receipts_now)

    :ok
  end

  defp await(plan, until_us) do
    if LogEvidence.settled?(plan.selectors, plan.results) do
      plan
    else
      alias = plan.alias

      receive do
        {^alias, _, _} = message -> await(take(plan, message), until_us)
      after
        max(div(until_us - now_us(), 1_000), 0) -> plan
      end
    end
  end

  defp drain(%{alias: alias} = plan) do
    receive do
      {^alias, _, _} = message -> drain(take(plan, message))
    after
      0 -> plan
    end
  end

  # A block is credited to the route that is reading it until evidence arrives.
  defp take(plan, {_alias, selector, {:route, instance_id}}) do
    if Map.has_key?(plan.results, selector),
      do: plan,
      else: %{plan | sources: Map.put(plan.sources, selector, instance_id)}
  end

  # A header settles its block only when it is the requested block and its bloom rules this
  # request's filter out. A failure never replaces evidence that already arrived.
  defp take(plan, {_alias, selector, {:header, header}}) do
    if not Map.has_key?(plan.results, selector) and not Map.has_key?(plan.proving, selector) and
         LogEvidence.names?(selector, header) and
         LogProof.bloom(header, plan.filter) == :ruled_out,
       do: put_result(plan, selector, {:ruled_out, header}),
       else: plan
  end

  defp take(plan, {_alias, selector, {:unverified, _reason} = evidence}),
    do: %{plan | results: Map.put_new(plan.results, selector, evidence)}

  defp take(plan, {_alias, selector, evidence}), do: put_result(plan, selector, evidence)

  defp wait_until(plan, ctx, started_us) do
    budget_us = max(@wait_ms * 1_000 - plan.waited_us, 0)
    min(started_us + budget_us, RequestContext.deadline_us(ctx) - @delivery_reserve_us)
  end

  # Missing logs in a numbered block the answer left empty convict only when a fresh header names
  # the evidence's hash, read from a route other than the evidence's source unless that source is
  # the answering route: its own block then shows its empty answer wrong. Rows naming another
  # hash at a settled height convict only when a route that is neither the source nor the
  # answering one names it. Another hash leaves the answer unverified, as does no header in time
  # for rows naming another block; an empty answer without one is held.
  defp confirm({:contradicted, :missing} = verdict, plan, rows, _head, channel, until_us) do
    vacant = LogEvidence.vacant(plan.selectors, plan.results, plan.filter, rows)

    outcomes =
      for {selector, hash} <- vacant do
        excluded = List.delete([Map.get(plan.sources, selector)], channel.instance_id)
        recheck(plan, selector, hash, excluded, until_us)
      end

    cond do
      :other in outcomes -> {:unverified, :sources_disagree}
      Enum.all?(outcomes, &(&1 == :same)) -> verdict
      true -> {:unverified, :unconfirmed}
    end
  end

  defp confirm({:unverified, :different_block} = verdict, plan, rows, head, channel, until_us) do
    with {:ok, selector, hash} <- LogEvidence.fork(plan.selectors, plan.results, rows, head),
         source = Map.get(plan.sources, selector),
         true <- source not in [nil, channel.instance_id] do
      case recheck(plan, selector, hash, [source, channel.instance_id], until_us) do
        :same -> {:contradicted, :different_block}
        :other -> {:unverified, :sources_disagree}
        :none -> verdict
      end
    else
      _no_second_source -> verdict
    end
  end

  defp confirm(verdict, _plan, _rows, _head, _channel, _until_us), do: verdict

  # Rows in a block proven only by its bloom need its receipts, which an empty bloom excludes even
  # for a filter that admits every log, so they are asked for by name. The block is fetched again
  # within the same wait and keeps its bloom when they do not arrive in time.
  defp prove_rows({:unverified, :bloom_only}, plan, rows, head, until_us) do
    proving = for {_selector, {:ruled_out, _header}} = entry <- plan.results, into: %{}, do: entry
    plan = %{plan | results: Map.drop(plan.results, Map.keys(proving)), proving: proving}
    plan = proving |> Map.keys() |> Enum.reduce(plan, &fetch(&2, &1, :all))
    request_receipts(plan)
    plan = await(plan, until_us)

    results =
      Map.merge(proving, plan.results, fn _selector, bloom, found ->
        if match?({:verified, _block}, found), do: found, else: bloom
      end)

    plan = %{plan | results: results, proving: %{}}
    {LogEvidence.judge(plan.selectors, results, plan.filter, rows, head), plan}
  end

  defp prove_rows(verdict, plan, _rows, _head, _until_us), do: {verdict, plan}

  # One header read now, from the first usable route not excluded. A verified header replaces
  # the profile's hint at its number.
  defp recheck(plan, selector, hash, excluded, until_us) do
    with true <- until_us > now_us(),
         %Channel{} = route <- second_route(plan, excluded, until_us),
         {:ok, json} <- header_at(route, plan, selector, until_us),
         {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(selector, header) do
      Cache.put_header(plan.scope, selector, header, route.instance_id)
      if header.hash == hash, do: :same, else: :other
    else
      _no_header -> :none
    end
  end

  defp second_route(%{candidates: {channel, rest}}, excluded, until_us),
    do: Enum.find(routes(channel, rest, until_us), &(&1.instance_id not in excluded))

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

  # The usable routes among the request's next candidates, one per upstream instance, opening a
  # channel no request has used yet by `until_us`. Other instances come before the attempt's own
  # route, which may also appear in the candidates on another transport. Candidates all come from
  # the request's one routing profile.
  defp routes(channel, rest, until_us) do
    rest
    |> peek(until_us, @lookahead, [])
    |> Enum.reject(&(&1.instance_id == channel.instance_id))
    |> Kernel.++([channel])
    |> Enum.filter(&usable?/1)
    |> Enum.uniq_by(& &1.instance_id)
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
  # nor one that refuses a method the evidence needs, by declaration or as learned for system
  # reads.
  defp usable?(%Channel{} = channel) do
    not UpstreamAdmission.declared?(channel.template_provider_config) and
      Enum.all?(@methods, fn method ->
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
