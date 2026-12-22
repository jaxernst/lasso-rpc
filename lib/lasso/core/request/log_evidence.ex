defmodule Lasso.RPC.LogEvidence do
  @moduledoc """
  Checks a covered `eth_getLogs` answer against its blocks' headers and receipts before the
  request accepts it. `LassoCore.LogEvidence` decides coverage and the verdict;
  `Lasso.RPC.LogProof` verifies the evidence.

  When the request sends its first logs attempt, each covered block missing from the cache gets
  one fetch, shared by every request that wants the block while it runs. The fetch reads the
  header first, as a system read pinned to a route of the request's own candidates: another
  upstream instance before the attempt's own route, and a route whose last evidence read for the
  profile missed `wait_ms/0` after the rest. When that source lacks the block, fails or returns
  evidence that does not verify, the fetch reads once more from the next route: at most two
  sources a block. A request does not wait on a route marked slow, nor join a fetch older than
  `wait_ms/0`; the fetch still fills the cache, and a later read within the bound clears the
  mark. A route with a declared request budget, or one that refuses a method the evidence needs,
  is never used. Receipts are read only when a waiting filter's bloom admits the block, or when
  an answer has rows while the header is still out. Fetches run outside the request's send
  budget, each read with its method's ordinary timeout. Verified headers and blocks are cached
  per chain by hash, within `cache_bytes/0` for the node, so later reads of the block take no
  further call. A fetch, and the hint from a block number to its hash, belong to the request's
  profile: one profile's providers never decide which block another profile's request is
  checked against.

  An accepted answer waits for missing evidence at most `wait_ms/0` in all per request, and
  never past the request deadline less `delivery_reserve_us/0`. Late, failed or unreadable
  evidence, a crash, or the node's fetch limit leaves the answer as it is, unverified, with a
  reason. Its bytes are never changed. Rows naming another block at a settled height convict
  only when a second source, neither the answering upstream nor the first, reports the
  evidence's block within the same wait. Only a contradiction rejects the answer, which then
  fails over like a typed head-policy rejection.
  """

  require Logger

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.RPC.{ChainState, Channel, LogProof, RequestContext, RequestOptions}
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestPipeline
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.Selection.CandidateCursor
  alias LassoCore.LogEvidence

  @table :lasso_log_evidence
  @order :lasso_log_evidence_order
  @wait_ms 500
  @delivery_reserve_us 50_000
  @cache_bytes 64 * 1024 * 1024
  @max_fetches 32
  @lookahead 3
  @event [:lasso, :rpc, :log_evidence]

  @type plan :: map() | {:uncovered, atom()} | nil

  @spec create_table!() :: atom()
  def create_table! do
    :ets.new(@order, [:named_table, :public, :ordered_set, write_concurrency: true])

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])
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
  The most the node's cache of verified headers and blocks holds, in bytes: 64 MB unless the
  `:lasso, :log_evidence_cache_bytes` application setting says otherwise.
  """
  @spec cache_bytes() :: pos_integer()
  def cache_bytes, do: Application.get_env(:lasso, :log_evidence_cache_bytes, @cache_bytes)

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
    {finding({:unverified, reason}, :none, []), plan}
  end

  def check(%{} = plan, %{ctx: ctx, attempt: %{decision: {:ok, %Success{} = answer}}} = walk) do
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
          confirm(verdict, drain(plan), rows, head, walk.channel, until_us)

        _unreadable ->
          {{:unverified, :unreadable_answer}, plan}
      end

    waited_us = now_us() - started_us
    basis = basis(plan, walk.channel)
    emit(verdict, basis, waited_us, walk, plan.calls)

    {finding(verdict, basis, blocks(plan)),
     %{plan | waited_us: plan.waited_us + waited_us, calls: 0}}
  rescue
    error ->
      Logger.warning("Log evidence check failed: #{Exception.message(error)}")
      {finding({:unverified, :evidence_failed}, :none, []), plan}
  end

  def check(plan, _walk), do: {finding({:unverified, :unreadable_answer}, :none, []), plan}

  defp finding(verdict, basis, blocks), do: %{verdict: verdict, basis: basis, blocks: blocks}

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

  defp begin(scope, selectors, filter, candidates) do
    plan = %{
      scope: scope,
      candidates: candidates,
      selectors: selectors,
      filter: filter,
      results: %{},
      headers: %{},
      fetchers: %{},
      alias: :erlang.alias(),
      sources: %{},
      tried: %{},
      slow: %{},
      calls: 0,
      waited_us: 0
    }

    Enum.reduce(selectors, plan, fn selector, plan ->
      case cached(scope, selector, filter) do
        {:settled, evidence, source} -> settle(plan, selector, evidence, source)
        :missing -> fetch(plan, selector)
      end
    end)
  end

  defp cached(scope, selector, filter) do
    case cached_evidence(scope, selector) do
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
  defp fetch(plan, selector) do
    %{scope: scope, candidates: candidates} = plan
    subscriber = {plan.alias, plan.filter}

    case owner(scope, selector) do
      {pid, started_us} ->
        if late?(started_us) do
          put_result(plan, selector, {:unverified, :evidence_late})
        else
          send(pid, {:join, subscriber})
          joined(plan, scope, selector, pid)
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
  defp joined(plan, scope, selector, pid) do
    plan = %{plan | fetchers: Map.put(plan.fetchers, selector, pid)}

    case cached(scope, selector, plan.filter) do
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
    claimed(scope, selector, subscriber, candidates, 2)
  after
    release_fetch()
  end

  defp claimed(scope, selector, subscriber, candidates, tries) do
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

        nil when tries > 1 ->
          claimed(scope, selector, subscriber, candidates, tries - 1)

        nil ->
          deliver([subscriber], selector, {:unverified, :evidence_busy})
      end
    end
  end

  # The fetch reads from the first of its routes, and from the second only when the first lacks
  # the block, fails or returns evidence that does not verify: at most two sources a block.
  defp run(scope, selector, subscriber, {channel, rest}) do
    timeout_ms = max(timeout_ms("eth_getBlockByNumber"), timeout_ms("eth_getBlockReceipts"))
    fetch = %{scope: scope, selector: selector, subscribers: [subscriber], header: nil}

    case routes(scope, channel, rest, now_us() + timeout_ms * 1_000) do
      [route | spare] ->
        fetch
        |> Map.merge(%{
          chain_id: elem(scope, 0),
          timeout_ms: timeout_ms,
          spare: Enum.take(spare, 1)
        })
        |> use_route(route)
        |> collect()

      [] ->
        finish(fetch, {:unverified, :no_evidence_route})
    end
  end

  defp use_route(fetch, route) do
    fetch =
      Map.merge(fetch, %{
        route: route,
        pace: pace(fetch.scope, route),
        header: nil,
        receipts: :idle,
        reads: %{},
        until_us: now_us() + (2 * fetch.timeout_ms + 1_000) * 1_000
      })

    for subscriber <- fetch.subscribers, do: send_route(subscriber, fetch)
    start_read(fetch, :header)
  end

  defp collect(fetch) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(fetch.reads, ref) ->
        {{kind, started_us}, reads} = Map.pop(fetch.reads, ref)
        result = read_result(reason)
        record_pace(fetch, started_us, result)

        case read_done(%{fetch | reads: reads}, kind, result) do
          {:continue, fetch} ->
            collect(fetch)

          {:done, %{spare: [route]} = fetch, {:unverified, _reason}} ->
            collect(use_route(%{fetch | spare: []}, route))

          {:done, fetch, evidence} ->
            finish(fetch, evidence)
        end

      {:join, subscriber} ->
        send_route(subscriber, fetch)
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
        mark_slow(fetch.scope, fetch.route)
        finish(fetch, {:unverified, :evidence_late})
    end
  end

  defp read_done(fetch, :header, {:ok, json}) do
    with {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(fetch.selector, header) do
      put_header(fetch.scope, fetch.selector, header, fetch.route.instance_id)
      deliver(fetch.subscribers, fetch.selector, {:header, header})
      fetch = maybe_receipts(%{fetch | header: {header, json}}, fetch.subscribers, header)

      case fetch.receipts do
        :idle -> {:done, fetch, nil}
        {:read, receipts} -> block(fetch, json, receipts)
        :running -> {:continue, fetch}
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

  defp block(fetch, json, receipts) do
    evidence = LogProof.verify_block(json, receipts)
    put_block(fetch.chain_id, evidence, fetch.route.instance_id)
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

  defp start_read(fetch, kind) do
    %{route: route, chain_id: chain_id, selector: selector, timeout_ms: timeout_ms} = fetch

    {_pid, ref} =
      spawn_monitor(fn ->
        exit({:evidence, read(route, chain_id, kind, selector, timeout_ms)})
      end)

    for {alias, _filter} <- fetch.subscribers, do: send(alias, {alias, :call})
    %{fetch | reads: Map.put(fetch.reads, ref, {kind, now_us()})}
  end

  # The final evidence reaches every subscriber, including one whose join is still queued. A
  # fetch that ended on a header alone gives a late joiner that header.
  defp finish(fetch, evidence) do
    if evidence, do: deliver(fetch.subscribers, fetch.selector, evidence)

    late =
      case {evidence, fetch.header} do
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

  defp send_route({alias, _filter}, %{selector: selector, route: route, pace: pace}),
    do: send(alias, {alias, selector, {:route, route.instance_id, pace}})

  defp read_result({:evidence, value}), do: value
  defp read_result(_crash), do: {:error, :evidence_failed}

  defp read(route, chain_id, kind, selector, timeout_ms) do
    {method, params} = evidence_call(kind, selector)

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

  defp timeout_ms(method), do: MethodPolicy.timeout_for(method)

  # An answer with rows needs receipts even while a header is still out.
  defp request_receipts(plan) do
    for {selector, pid} <- plan.fetchers,
        not Map.has_key?(plan.results, selector),
        not Map.has_key?(plan.headers, selector),
        do: send(pid, :receipts_now)

    :ok
  end

  defp await(plan, until_us) do
    if LogEvidence.settled?(plan.selectors, Map.merge(plan.slow, plan.results)) do
      plan
    else
      alias = plan.alias

      receive do
        {^alias, _, _} = message -> await(take(plan, message), until_us)
        {^alias, :call} = message -> await(take(plan, message), until_us)
      after
        max(div(until_us - now_us(), 1_000), 0) -> plan
      end
    end
  end

  defp drain(%{alias: alias} = plan) do
    receive do
      {^alias, _, _} = message -> drain(take(plan, message))
      {^alias, :call} = message -> drain(take(plan, message))
    after
      0 -> plan
    end
  end

  defp take(plan, {_alias, :call}), do: %{plan | calls: plan.calls + 1}

  # A block is credited to the route that is reading it until evidence arrives. An answer does
  # not wait on a route whose last evidence read missed the wait bound.
  defp take(plan, {_alias, selector, {:route, instance_id, pace}}) do
    tried = Map.update(plan.tried, selector, [instance_id], &[instance_id | &1])

    slow =
      case pace do
        :slow -> Map.put(plan.slow, selector, true)
        :ok -> Map.delete(plan.slow, selector)
      end

    plan = %{plan | tried: tried, slow: slow}

    if Map.has_key?(plan.results, selector),
      do: plan,
      else: %{plan | sources: Map.put(plan.sources, selector, instance_id)}
  end

  # A header settles its block only when it is the requested block and its bloom rules this
  # request's filter out. A failure never replaces evidence that already arrived.
  defp take(plan, {_alias, selector, {:header, header}}) do
    plan = %{plan | headers: Map.put(plan.headers, selector, header)}

    if not Map.has_key?(plan.results, selector) and LogEvidence.names?(selector, header) and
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

  # Rows naming another block at a settled height convict the answer only when a second
  # upstream, neither the answering one nor the first source, returns the header the evidence
  # names there. A second source naming yet another block leaves the answer unverified, as
  # does one source alone.
  defp confirm({:unverified, :different_block} = verdict, plan, rows, head, channel, until_us) do
    with {:ok, selector, hash} <- LogEvidence.fork(plan.selectors, plan.results, rows, head),
         source = Map.get(plan.sources, selector),
         true <- source not in [nil, channel.instance_id],
         true <- length(Map.get(plan.tried, selector, [])) < 2 and until_us > now_us(),
         %Channel{} = route <- second_route(plan, [source, channel.instance_id], until_us) do
      plan = %{plan | calls: plan.calls + 1}

      with {:ok, json} <- header_at(route, plan, selector, until_us),
           {:verified, header} <- LogProof.verify_header(json),
           true <- LogEvidence.names?(selector, header) do
        if header.hash == hash,
          do: {{:contradicted, :different_block}, plan},
          else: {{:unverified, :sources_disagree}, plan}
      else
        _no_header -> {verdict, plan}
      end
    else
      _no_second_source -> {verdict, plan}
    end
  end

  defp confirm(verdict, plan, _rows, _head, _answering, _until_us), do: {verdict, plan}

  defp second_route(%{scope: scope, candidates: {channel, rest}}, excluded, until_us) do
    scope
    |> routes(channel, rest, until_us)
    |> Enum.find(&(&1.instance_id not in excluded and pace(scope, &1) == :ok))
  end

  # One header read within the answer's remaining wait. A read still out at the bound is left
  # to finish on its own.
  defp header_at(route, plan, selector, until_us) do
    timeout_ms = max(div(until_us - now_us(), 1_000), 1)
    chain_id = elem(plan.scope, 0)

    {pid, ref} =
      spawn_monitor(fn ->
        exit({:evidence, read(route, chain_id, :header, selector, timeout_ms)})
      end)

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

  # Whose headers the verdict rests on: the answering upstream's own for any block makes the
  # whole verdict same-source.
  defp basis(%{sources: sources}, %Channel{instance_id: answering}) do
    cond do
      map_size(sources) == 0 -> :none
      answering in Map.values(sources) -> :same_source
      true -> :independent
    end
  end

  # The blocks whose verified evidence the verdict was judged against, by hash.
  defp blocks(%{selectors: selectors, results: results}) do
    for selector <- selectors,
        {kind, %{hash: hash}} <- [Map.get(results, selector)],
        kind in [:verified, :ruled_out],
        do: hash
  end

  # The usable routes among the request's next candidates in the attempt's profile, one per
  # upstream instance: other instances before the attempt's own route, and routes whose last
  # evidence read missed the wait bound after the rest.
  defp routes(scope, channel, rest, deadline_us) do
    others =
      rest
      |> peek(deadline_us, @lookahead, [])
      |> Enum.filter(&(&1.instance_id != channel.instance_id and &1.profile == channel.profile))

    (others ++ [channel])
    |> Enum.filter(&usable?/1)
    |> Enum.uniq_by(& &1.instance_id)
    |> Enum.sort_by(&(pace(scope, &1) == :slow))
  end

  # Whether a route's last evidence read for the profile missed the wait bound. Any read that
  # does marks it slow; a later successful read within the bound clears it.
  defp pace(scope, %Channel{} = route) do
    if :ets.member(@table, pace_key(scope, route)), do: :slow, else: :ok
  rescue
    ArgumentError -> :ok
  end

  defp record_pace(fetch, started_us, result) do
    cond do
      late?(started_us) -> mark_slow(fetch.scope, fetch.route)
      match?({:ok, _value}, result) -> forget(pace_key(fetch.scope, fetch.route))
      true -> :ok
    end
  end

  defp mark_slow(scope, route) do
    :ets.insert(@table, {pace_key(scope, route), true})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp forget(key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp pace_key(scope, %Channel{} = route), do: {scope, :slow, route.instance_id, route.transport}

  defp peek(_source, _deadline_us, 0, acc), do: Enum.reverse(acc)

  defp peek([%Channel{} = channel | rest], deadline_us, n, acc),
    do: peek(rest, deadline_us, n - 1, [channel | acc])

  defp peek(%CandidateCursor{} = cursor, deadline_us, n, acc) do
    case CandidateCursor.next(%{cursor | deadline_us: deadline_us}) do
      {:ok, channel, rest} -> peek(rest, deadline_us, n - 1, [channel | acc])
      _done -> Enum.reverse(acc)
    end
  end

  defp peek(_source, _deadline_us, _n, acc), do: Enum.reverse(acc)

  defp usable?(%Channel{} = channel) do
    config = channel.template_provider_config || %{}

    Map.get(config, :request_budget) == nil and
      Enum.all?(
        ["eth_getBlockByNumber", "eth_getBlockByHash", "eth_getBlockReceipts"],
        &AdapterFilter.method_supported?(channel, &1)
      )
  end

  # The cache holds verified headers and blocks by hash, shared by the chain's profiles because
  # a hash proves its content, and a hint from each number read to the hash of the header the
  # profile's own route returned at it. A hint, and a fetch claim, belong to the profile whose
  # route supplied them: a header proves only its own hash, so one profile's provider never
  # names the block at a height for another profile. A reorg only moves a hint. Entries leave
  # oldest first once the node's total passes the bound.
  defp cached_evidence({chain_id, _profile}, {:hash, hash}), do: cached_hash(chain_id, hash)

  defp cached_evidence({chain_id, _profile} = scope, {:number, number}) do
    case lookup({scope, :number, number}) do
      {:ok, hash} -> cached_hash(chain_id, hash)
      :none -> nil
    end
  end

  defp cached_hash(chain_id, hash) do
    case {lookup({chain_id, :block, hash}), lookup({chain_id, :header, hash})} do
      {{:ok, {source, block}}, _header} -> {:verified, block, source}
      {:none, {:ok, {source, header}}} -> {:header, header, source}
      {:none, :none} -> nil
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, _seq, value}] -> {:ok, value}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp put_header({chain_id, _profile} = scope, selector, %{hash: hash} = header, source) do
    put({chain_id, :header, hash}, {source, header})

    case selector do
      {:number, number} -> put({scope, :number, number}, hash)
      {:hash, _hash} -> :ok
    end
  end

  defp put_block(chain_id, {:verified, %{hash: hash} = block}, source),
    do: put({chain_id, :block, hash}, {source, block})

  defp put_block(_chain_id, _evidence, _source), do: :ok

  defp put(key, value) do
    bytes = :erlang.external_size(value)
    seq = :ets.update_counter(@table, :seq, {2, 1}, {:seq, 0})
    :ets.insert(@table, {key, seq, value})
    :ets.insert(@order, {seq, key, bytes})
    evict(:ets.update_counter(@table, :bytes, {2, bytes}, {:bytes, 0}))
  rescue
    ArgumentError -> :ok
  end

  # Each evicting writer takes its own oldest entry, so concurrent writers never count a byte
  # twice, and an entry rewritten since is left to its newer sequence number.
  defp evict(total), do: evict(total, cache_bytes())

  defp evict(total, bound) when total <= bound, do: :ok

  defp evict(_total, bound) do
    with seq when is_integer(seq) <- :ets.first(@order),
         [{^seq, key, bytes}] <- :ets.take(@order, seq) do
      :ets.select_delete(@table, [{{key, seq, :_}, [], [true]}])
      evict(:ets.update_counter(@table, :bytes, {2, -bytes}), bound)
    else
      :"$end_of_table" -> :ok
      [] -> evict(:ets.update_counter(@table, :bytes, {2, 0}), bound)
    end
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

  defp emit(verdict, basis, waited_us, walk, calls \\ 0) do
    {tag, reason} =
      case verdict do
        :matched -> {:matched, :none}
        {tag, reason} -> {tag, reason}
      end

    :telemetry.execute(@event, %{count: 1, wait_us: waited_us, evidence_calls: calls}, %{
      chain_id: walk.ctx.chain_id,
      provider_id: walk.channel.provider_id,
      verdict: tag,
      reason: reason,
      basis: basis
    })
  end

  defp now_us, do: System.monotonic_time(:microsecond)
end
