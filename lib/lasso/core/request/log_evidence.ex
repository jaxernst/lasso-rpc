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
  answering one, and last, for ten seconds, a route whose reads failed or ended after the wait,
  as `LassoCore.LogEvidence.source_order/3` decides. One route's reads get at most 2 s in total.
  When they fail or their evidence does not verify, the fetch reads one more route while a request
  it serves is still running, except for a numbered block above the known head, so a poll for a
  block that does not exist yet costs one header read.
  `Lasso.RPC.LogEvidence.Cache` keeps what verifies. A fetch belongs to the request's profile; the
  request that starts it chooses its routes, and others in the profile may join it.

  An answer waits for evidence at most `wait_ms/0` per request, and never within 50 ms of the
  deadline. Missing or unreadable evidence alone leaves it unchanged and unverified; an answer
  already held or disputed can still be replaced, or end in the dispute error. A node runs at most
  32 fetches, and each header read for one answer counts as one: with none free it is not made,
  which leaves that header missing and says nothing about its provider.
  Within that wait, rows in a block proven only by its bloom get its receipts from a further
  fetch. No header proves logs wrong; only receipts do. Rows naming another block than the
  evidence's are judged by that block's receipts, read by hash, and an answer missing a log of a
  numbered block is refused only once its own upstream's header names the evidence's block.
  Only a contradiction rejects the answer, which then fails over like a typed head-policy
  rejection.
  """

  require Logger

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
  @delivery_reserve_us 50_000
  @max_fetches 32
  @max_proof_fetches 8
  @max_proof_headers 16
  @proof_poll_ms 5
  # Reads time themselves out at the proof's deadline, rounded down to the millisecond, so a proof
  # that waited on a read that never answered ends a few milliseconds before it.
  @deadline_slack_us 20_000
  @lookahead 3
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
          plan = await(plan, until_us)
          verdict = LogEvidence.judge(plan.selectors, plan.results, plan.filter, rows)
          {verdict, plan} = prove_rows(verdict, plan, rows, until_us)
          settle(verdict, %{plan | backed: false}, rows, walk.channel, until_us)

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
    for {ref, _selector} <- owners, do: Process.demonitor(ref, [:flush])
    flush(alias)
  end

  def close(_plan), do: :ok

  # Evidence delivered after the last wait and before the alias ended.
  defp flush(alias) do
    receive do
      {^alias, _, _, _} -> flush(alias)
    after
      0 -> :ok
    end
  end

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
  hash a side's rows all name, or by number for a fork or when no side names one hash, through the
  same fetch, cache and route order as a covered answer; a fetch this starts reads every upstream
  of either side's operator last. Independence is by operator: an upstream counts as a third only
  when its operator is known and is neither side's. A side without rows in a block whose receipts
  hold logs is `:omitted`, never `:contradicted`, and only when its own upstream's header names
  that block and no header from a third upstream names another hash in time: it returned nothing
  that names a block, so it may stand on another branch. `facts.own_source` names, per side, the
  blocks whose evidence came from an upstream of that side's operator, `facts.third_source` the
  blocks whose evidence came from a third upstream, `facts.missing` the blocks that side's own
  upstream answered with no block, so has not reached, and `facts.reached` those it answered with
  a header, `facts.forked` among them those whose header named another block, and `facts.beyond`
  the blocks where that side has rows the evidence's receipts cannot judge. A failed read is in
  none, and evidence from an upstream whose operator is unknown is in neither source list.
  `facts.cut` is true when the proof ran to `deadline_us`, so a read it made did not come back in
  time. Without `verify_logs: full` every block is `:unproven` and nothing is read.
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
    owners = %{lane: lane, peer: peer}
    candidates = {lane, evidence_routes(ctx, [])}
    scope = {ctx.chain_id, lane.profile}
    selected = Enum.uniq(Map.values(selectors))
    slots = {:proof, deadline_us}
    plan = begin(scope, selected, criteria, candidates, share(ctx), [lane, peer], slots)
    own_reads = read_own(plan, sides, blocks, deadline_us)

    {plan, own_heads} =
      try do
        plan = await(plan, deadline_us)
        {plan, collect_own(own_reads, %{}, deadline_us)}
      after
        close(plan)
        for ref <- Map.keys(own_reads), do: Process.demonitor(ref, [:flush])
      end

    verdicts =
      Map.new(owners, fn {side, _channel} ->
        {side, for(n <- numbers, do: {n, block_verdict(plan, selectors[n], rows[side], n)})}
      end)

    operators = source_operators(plan, [lane, peer], numbers, deadline_us)
    source_of = fn n -> Map.get(operators, plan.sources[selectors[n]], :unattributed) end

    own =
      Map.new(owners, fn {side, channel} ->
        {side, for(n <- numbers, source_of.(n) == SiblingLast.operator(channel), do: n)}
      end)

    third_source = for n <- numbers, independent?(source_of.(n), [lane, peer]), do: n

    beyond =
      Map.new(owners, fn {side, _channel} ->
        {side,
         for(
           n <- numbers,
           LogEvidence.outside_receipts?(plan.results[selectors[n]], in_block(rows[side], n)),
           do: n
         )}
      end)

    {confirmed, judged, reads} =
      confirm_sides(plan, {sides, rows}, verdicts, selectors, own_heads, deadline_us)

    bound = Map.new(verdicts, fn {side, by} -> {side, bound(plan, selectors, rows[side], by)} end)

    {confirmed, bound, third, refuted, named_by_third} =
      corroborate(
        plan,
        {sides, rows},
        bound,
        {confirmed, judged, reads, own_heads},
        numbers,
        deadline_us
      )

    facts =
      Map.merge(reads, %{
        own_source: own,
        third_source: third_source,
        beyond: beyond,
        bound: Map.new(bound, fn {side, hashes} -> {side, Enum.sort(Map.keys(hashes))} end),
        corroborated: third,
        backed: backed(own_heads, named_by_third, rows, numbers),
        refuted: refuted,
        cut: deadline_us - now_us() < @deadline_slack_us
      })

    {:log_proof, Map.put(confirmed, :facts, facts)}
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
    none = %{lane: [], peer: []}

    facts = %{
      own_source: none,
      third_source: [],
      missing: none,
      reached: none,
      forked: none,
      beyond: none,
      bound: none,
      corroborated: none,
      backed: none,
      refuted: none,
      failed: true
    }

    {:log_proof, %{lane: verdicts, peer: verdicts, facts: facts}}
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

  # Receipts read by number are of the branch their source is on, which need not be the one an
  # answer without rows was read from, so they never clear that answer.
  defp block_verdict(plan, selector, by_block, number) do
    rows = in_block(by_block, number)

    if misdated?(plan, rows) do
      :contradicted
    else
      case LogEvidence.proven(selector, Map.get(plan.results, selector), plan.filter, rows) do
        :matched when rows == [] and elem(selector, 0) == :number -> :unproven
        verdict -> verdict
      end
    end
  end

  # Any verified header of the block these rows name dates them, whichever read brought it and
  # whether or not its receipts came.
  defp misdated?(%{scope: {chain_id, _profile}}, [_ | _] = rows) do
    with [hash] <- LogEvidence.block_hashes(rows),
         timestamp when is_integer(timestamp) <- Cache.timestamp(chain_id, hash) do
      LogEvidence.misdated?(rows, hash, timestamp)
    else
      _undated -> false
    end
  end

  defp misdated?(_plan, _rows), do: false

  defp in_block(%{} = by_block, number), do: Map.get(by_block, number, [])
  defp in_block(unreadable, _number), do: unreadable

  # Each side's own header by number where the sides hold different blocks or only one holds
  # rows, read beside the evidence so the proof knows which block each provider itself has there.
  # Each read claims one of the node's header slots in its own process, so none delays another.
  defp read_own(plan, sides, blocks, until_us) do
    for {n, kind} <- blocks,
        kind == :fork or match?({:only, _}, kind),
        {side, {channel, _raw}} <- sides,
        until_us - now_us() >= 1_000,
        names_blocks?(plan, channel),
        {_pid, ref} <- [spawn_own_header(channel, plan, n, until_us)],
        into: %{},
        do: {ref, {side, n}}
  end

  defp spawn_own_header(route, plan, n, until_us) do
    chain_id = elem(plan.scope, 0)
    slots = header_slots(plan.slots)

    read = fn ->
      result =
        if claim_fetch(slots) do
          timeout_ms = max(div(until_us - now_us(), 1_000), 1)
          counted_read(route, chain_id, {:number, n}, timeout_ms, slots)
        else
          {:error, :evidence_busy}
        end

      exit({:evidence, result})
    end

    :erlang.spawn_opt(read, [:monitor])
  end

  # Per side and block, the hash its own header named, or `:absent` when it has no such block.
  defp collect_own(reads, heads, _until_us) when map_size(reads) == 0, do: heads

  defp collect_own(reads, heads, until_us) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(reads, ref) ->
        {{_side, n} = key, reads} = Map.pop(reads, ref)

        case named_or_absent(read_result(reason), {:number, n}) do
          nil -> collect_own(reads, heads, until_us)
          head -> collect_own(reads, Map.put(heads, key, head), until_us)
        end
    after
      max(div(until_us - now_us(), 1_000), 0) -> heads
    end
  end

  # A side whose own header names another block than its rows is judged by the receipts of the
  # block its rows name (`vouch/5`), not by that header. A side the evidence's block
  # leaves out is wrong only when its own upstream's header names the evidence's hash; no other
  # source can convict it. An upstream may answer its header from another node or a cache, so a
  # header from a third upstream, neither the side's, nor the evidence's source, nor one whose
  # rows name the hash, is read with it: naming another hash, it leaves the side unproven, and
  # silent or absent it changes nothing. When the side's own header names another hash, neither
  # side has settled the block, so a side matched there is unproven too. Own headers already read
  # beside the evidence are not read again; the rest start at once under the proof's deadline,
  # each holding one of the node's header slots, and none starts with under a millisecond left,
  # which is where a wait for the deadline can end.
  defp confirm_sides(plan, {sides, rows}, verdicts, selectors, own_heads, until_us) do
    confirm =
      for {side, by} <- verdicts,
          List.keymember?(by, :confirm, 1),
          names_blocks?(plan, elem(sides[side], 0)),
          {n, :confirm} <- by,
          {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <- [
            plan.results[selectors[n]]
          ],
          do: {side, n, hash}

    reads =
      for {side, n, hash} <- confirm,
          {channel, _raw} <- [sides[side]],
          until_us - now_us() >= 1_000,
          third <- [third_route(plan, {sides, rows}, {side, n, selectors[n]}, hash, until_us)],
          {role, route} <- [own: channel, third: third],
          role == :third or not Map.has_key?(own_heads, {side, n}),
          %Channel{} <- [route],
          {_pid, ref} <- [counted_header(route, plan, {:number, n}, until_us)],
          into: %{} do
        {ref, {side, n, role}}
      end

    read =
      try do
        collect_headers(reads, %{}, until_us)
      after
        for ref <- Map.keys(reads), do: Process.demonitor(ref, [:flush])
      end

    read = for {{side, n}, head} <- own_heads, into: read, do: {{side, n, :own}, head}

    outcomes =
      for {side, n, hash} <- confirm,
          role <- [:own, :third],
          {:ok, head} <- [Map.fetch(read, {side, n, role})],
          into: %{},
          do: {{side, n, role}, outcome(head, hash)}

    third_heads = for {{_side, n, :third}, head} <- read, is_binary(head), do: {n, head}

    disowned =
      Map.new(verdicts, fn {side, _by} ->
        {side,
         for(
           {{^side, n}, head} <- own_heads,
           head != :absent,
           named <- [named_in(rows[side], n)],
           named != nil and named != head,
           do: n
         )}
      end)

    moved = for {{_side, n, :own}, :other} <- outcomes, do: n
    {vouched, judged} = vouch(plan, {sides, rows}, disowned, selectors, until_us)

    confirmed =
      Map.new(verdicts, fn {side, by} ->
        {side,
         for {n, verdict} <- by do
           if n in disowned[side],
             do: vouched[{side, n}],
             else:
               after_header(
                 verdict,
                 outcomes[{side, n, :own}],
                 outcomes[{side, n, :third}],
                 n in moved
               )
         end}
      end)

    found =
      Map.merge(
        for(
          {{side, n, :own}, o} <- outcomes,
          o in [:absent, :same, :other],
          into: %{},
          do: {{side, n}, o}
        ),
        own_heads
      )

    heads = fn absent? ->
      Map.new(verdicts, fn {side, _by} ->
        {side, Enum.sort(for {{^side, n}, head} <- found, head == :absent == absent?, do: n)}
      end)
    end

    missing = heads.(true)
    reached = heads.(false)

    forked =
      Map.new(verdicts, fn {side, _by} ->
        {side,
         Enum.sort(
           Enum.uniq(disowned[side] ++ for({{^side, n, :own}, :other} <- outcomes, do: n))
         )}
      end)

    {confirmed, {judged, third_heads},
     %{
       missing: missing,
       reached: reached,
       forked: forked,
       refuted: refuted(plan, rows, verdicts, selectors, own_heads, outcomes)
     }}
  end

  # A third header naming another block also refutes the rows of whichever side names the
  # evidence's block, unless they're the lane's and the peer's own header names it too.
  defp refuted(plan, rows, verdicts, selectors, own_heads, outcomes) do
    Map.new(verdicts, fn {side, _by} ->
      {side,
       for(
         {{_side, n, :third}, :other} <- outcomes,
         {_kind, %{hash: hash}} <- [plan.results[selectors[n]]],
         named_in(rows[side], n) == hash,
         side == :peer or
           (own_heads[{:peer, n}] != hash and outcomes[{:peer, n, :own}] != :same),
         do: n
       )}
    end)
  end

  # A provider can answer logs from one node and headers by number from another, so its own
  # header naming another block convicts nothing by itself. Rows its own header disowns stay
  # unproven where they match the receipts of the block they name, fetched by hash, and are
  # contradicted only where those receipts disagree. A block no instance produces, or a failed,
  # late or unstarted fetch, leaves them unproven: a null from a third operator may only mean it
  # is on the other branch. A side without rows there is judged against the same receipts, by
  # side, height and hash, for `disprove/7`.
  defp vouch(plan, {sides, rows}, disowned, selectors, until_us) do
    wanted =
      for {side, numbers} <- disowned,
          n <- numbers,
          do: {side, n, named_in(rows[side], n)}

    have = fn {_side, n, hash} ->
      match?(%{hash: ^hash}, evidence_of(plan.results[selectors[n]]))
    end

    {held, missing} = Enum.split_with(wanted, have)

    fetched =
      if missing == [] or until_us - now_us() < 1_000 do
        nil
      else
        selected = Enum.uniq(for {_side, _n, hash} <- missing, do: {:hash, hash})
        # The side's own provider served those rows, so only the other side's comes last.
        last = Enum.uniq(for {side, _n, _hash} <- missing, do: elem(sides[other_side(side)], 0))

        fetch =
          begin(
            plan.scope,
            selected,
            plan.filter,
            plan.candidates,
            plan.share,
            last,
            plan.slots
          )

        try do
          await(fetch, until_us)
        after
          close(fetch)
        end
      end

    vouched =
      Map.new(held, fn {side, n, _hash} ->
        {{side, n}, vouched_verdict(plan, selectors[n], rows[side], n)}
      end)
      |> Map.merge(
        Map.new(missing, fn {side, n, hash} ->
          {{side, n},
           if(fetched,
             do: vouched_verdict(fetched, {:hash, hash}, rows[side], n),
             else: :unproven
           )}
        end)
      )

    judged =
      for {side, n, hash} <- missing,
          fetched != nil,
          other <- [other_side(side)],
          in_block(rows[other], n) == [],
          into: %{},
          do: {{other, n, hash}, block_verdict(fetched, {:hash, hash}, rows[other], n)}

    {vouched, judged}
  end

  defp vouched_verdict(plan, selector, by_block, n) do
    if block_verdict(plan, selector, by_block, n) in [:contradicted, :confirm],
      do: :contradicted,
      else: :unproven
  end

  defp evidence_of({_kind, %{} = evidence}), do: evidence
  defp evidence_of(_result), do: nil

  # Per side, each block where its rows matched evidence of the block they name, with that hash.
  defp bound(plan, selectors, by_block, by) do
    for {n, :matched} <- by,
        {kind, %{hash: hash}} when kind in [:verified, :ruled_out] <- [plan.results[selectors[n]]],
        named_in(by_block, n) in [nil, hash],
        into: %{},
        do: {n, hash}
  end

  # Sides naming different blocks, or one side naming two at a height, which leaves the other
  # side to be checked, are told apart by one instance of an operator that answered
  # neither: its headers by number for every differing block, read at once, each holding one of
  # the node's header slots. An instance that does not return all of them in time gives way to the
  # next, which is asked for all of them again, while the proof's deadline allows; the headers it
  # did return still count against a side they refute. Where a side has no evidence of a block
  # named, such as one in which only the other side has rows, that block's evidence is fetched by
  # hash and the side's rows judged against it. Per side, the blocks bound to evidence, those where
  # the headers named the bound block, and those where they named a block the side's rows are not
  # of: rows bound to or naming another hash, or rows that failed against the named block's
  # evidence, beside those the third headers read for `confirm_sides/6` refuted. Where the peer's
  # own header names the lane's block, another operator backs the lane, and that instance's header
  # refutes nothing there. A header backs rows only by the block they name, so a block the other
  # side's own header names is fetched too. A side fails against the block its rows name, or its
  # own header where it has none, once that block's receipts say otherwise (`disprove/7`).
  defp corroborate(
         plan,
         {sides, rows},
         bound,
         {confirmed, {judged, third_heads}, reads, own_heads},
         numbers,
         until_us
       ) do
    fork? =
      reads.forked.lane != [] or reads.forked.peer != [] or
        Enum.any?(numbers, fn n ->
          lane = named_in(rows.lane, n)
          peer = named_in(rows.peer, n)

          (lane != nil and peer != nil and lane != peer) or
            Enum.any?([:lane, :peer], &two_blocks?(in_block(rows[&1], n)))
        end)

    candidate? =
      fork? and
        Enum.any?([:lane, :peer], fn side ->
          not Enum.any?(confirmed[side], &(&1 in [:contradicted, :omitted]))
        end)

    {lane, _raw} = sides.lane
    {peer, _raw} = sides.peer

    {named, partial} =
      if candidate?,
        do:
          plan
          |> third_routes({:number, Enum.max(numbers)}, [lane, peer], lane, until_us)
          |> named_by_one(plan, numbers, until_us, []),
        else: {%{}, []}

    pairs = Enum.uniq(Enum.sort(named) ++ partial)
    vouched = named_by_other(own_heads, rows, numbers)
    named_blocks = {Enum.uniq(pairs ++ vouched), [lane, peer]}

    verdicts =
      Map.merge(judged, judged(plan, rows, bound, named_blocks, until_us), fn
        _key, earlier, :unproven -> earlier
        _key, _earlier, verdict -> verdict
      end)

    bound =
      for {{side, n, hash}, :matched} <- verdicts,
          named[n] == hash,
          reduce: bound,
          do: (bound -> put_in(bound, [side, n], hash))

    third =
      Map.new(bound, fn {side, hashes} ->
        {side, for(n <- numbers, Map.has_key?(named, n), named[n] == hashes[n], do: n)}
      end)

    refuted =
      Map.new(bound, fn {side, hashes} ->
        refuted =
          for {n, hash} <- pairs,
              of <- [Map.get(hashes, n) || named_in(rows[side], n)],
              side == :peer or of == nil or Map.get(own_heads, {:peer, n}) != of,
              refutes?(verdicts[{side, n, hash}], of, hash),
              do: n

        {side, Enum.uniq(reads.refuted[side] ++ refuted)}
      end)

    thirds = pairs ++ third_heads
    confirmed = disprove(plan, confirmed, verdicts, rows, own_heads, thirds, numbers)
    {confirmed, bound, third, refuted, named}
  end

  defp two_blocks?(rows) when is_list(rows),
    do: match?([_, _ | _], LogEvidence.block_hashes(rows))

  defp two_blocks?(_unreadable), do: false

  # The blocks a side's rows name that only the other side's own header names too.
  defp named_by_other(own_heads, rows, numbers) do
    for {side, other} <- [lane: :peer, peer: :lane],
        n <- numbers,
        hash <- [named_in(rows[side], n)],
        hash != nil and own_heads[{other, n}] == hash,
        named_in(rows[other], n) not in [nil, hash],
        do: {n, hash}
  end

  # A side without rows at a height is held to the block its own header names, unless a third
  # header names another block there, as in `after_header/4`, and left logs out at most: a header
  # read beside an empty answer doesn't show which block it was read from. Rows are dated once
  # more, now that every header the proof reads is in.
  defp disprove(plan, confirmed, verdicts, rows, own_heads, thirds, numbers) do
    Map.new(confirmed, fn {side, by} ->
      {side,
       for {n, verdict} <- Enum.zip(numbers, by) do
         {hash, against} =
           if in_block(rows[side], n) == [],
             do: {own_block(own_heads[{side, n}], n, thirds), :omitted},
             else: {named_in(rows[side], n), :contradicted}

         if verdicts[{side, n, hash}] in [:contradicted, :confirm] or
              misdated?(plan, in_block(rows[side], n)),
            do: against,
            else: verdict
       end}
    end)
  end

  defp own_block(hash, n, thirds) do
    contested? = Enum.any?(thirds, fn {at, named} -> at == n and named != hash end)
    if contested?, do: nil, else: hash
  end

  # A named block refutes rows that fail against its evidence, and rows of another block unless
  # that evidence matched them.
  defp refutes?(verdict, _of, _hash) when verdict in [:contradicted, :confirm], do: true
  defp refutes?(:matched, _of, _hash), do: false
  defp refutes?(_unread, of, hash), do: of != nil and of != hash

  defp other_side(:lane), do: :peer
  defp other_side(:peer), do: :lane

  # Per side, the blocks where a header of another operator, the third instance's by number or
  # the other side's own, named the block the side's rows name.
  defp backed(own_heads, named, rows, numbers) do
    Map.new([lane: :peer, peer: :lane], fn {side, other} ->
      {side,
       for(
         n <- numbers,
         block <- [named_in(rows[side], n)],
         block != nil,
         block in [Map.get(named, n), Map.get(own_heads, {other, n})],
         do: n
       )}
    end)
  end

  # The headers of the one instance that returned them all, and those of the instances before it
  # that returned only some: these can refute a side but never back one.
  defp named_by_one([route | routes], plan, numbers, until_us, partial) do
    if until_us - now_us() >= 1_000 do
      named = headers_by_number(route, plan, numbers, until_us)

      if map_size(named) == length(numbers),
        do: {named, partial},
        else: named_by_one(routes, plan, numbers, until_us, partial ++ Enum.sort(named))
    else
      {%{}, partial}
    end
  end

  defp named_by_one([], _plan, _numbers, _until_us, partial), do: {%{}, partial}

  # Each side's rows judged against a named block's evidence where the side has no evidence of
  # that block yet and its rows name no other, by side, height and hash.
  defp judged(plan, rows, bound, {named, owners}, until_us) do
    wanted =
      for {side, hashes} <- bound,
          {n, hash} <- named,
          hashes[n] != hash,
          named_in(rows[side], n) in [nil, hash],
          do: {side, n, hash}

    if wanted == [] or until_us - now_us() < 1_000 do
      %{}
    else
      selectors = Enum.uniq(for {_side, _n, hash} <- wanted, do: {:hash, hash})

      fetched =
        begin(plan.scope, selectors, plan.filter, plan.candidates, plan.share, owners, plan.slots)

      fetched =
        try do
          await(fetched, until_us)
        after
          close(fetched)
        end

      Map.new(wanted, fn {side, n, hash} = key ->
        {key, block_verdict(fetched, {:hash, hash}, rows[side], n)}
      end)
    end
  end

  # The hash each verified header by number named, for the blocks whose read returned in time.
  defp headers_by_number(route, plan, numbers, until_us) do
    reads =
      for n <- numbers,
          {_pid, ref} <- [counted_header(route, plan, {:number, n}, until_us)],
          into: %{},
          do: {ref, n}

    try do
      collect_named(reads, %{}, until_us)
    after
      for ref <- Map.keys(reads), do: Process.demonitor(ref, [:flush])
    end
  end

  defp collect_named(reads, named, _until_us) when map_size(reads) == 0, do: named

  defp collect_named(reads, named, until_us) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(reads, ref) ->
        {n, reads} = Map.pop(reads, ref)

        case read_hash(read_result(reason), {:number, n}) do
          nil -> collect_named(reads, named, until_us)
          hash -> collect_named(reads, Map.put(named, n, hash), until_us)
        end
    after
      max(div(until_us - now_us(), 1_000), 0) -> named
    end
  end

  defp after_header(:confirm, :same, third, _moved?) when third != :other, do: :omitted
  defp after_header(:confirm, _own, _third, _moved?), do: :unproven
  defp after_header(:matched, _own, _third, true), do: :unproven
  defp after_header(verdict, _own, _third, _moved?), do: verdict

  # A route whose reads failed lately is not asked, since every such proof would wait on it.
  defp third_route(plan, {sides, rows}, {side, n, selector}, hash, until_us) do
    {channel, _raw} = sides[side]
    namers = for {other, {c, _raw}} <- sides, named_in(rows[other], n) == hash, do: c.instance_id
    excluded = [Map.get(plan.sources, selector) | namers]
    answered = for {_side, {c, _raw}} <- sides, do: c

    with %Channel{} = route <-
           plan
           |> third_routes({:number, n}, answered, channel, until_us)
           |> Enum.find(&(&1.instance_id not in excluded)),
         false <- LogEvidence.failed_since?(failed_at({plan.scope, route.instance_id}), now_us()) do
      route
    else
      _none -> nil
    end
  end

  # A header read outside any fetch holds one of the node's header slots until it ends; with none
  # free before the deadline it is not read.
  defp counted_header(route, plan, selector, until_us) do
    slots = header_slots(plan.slots)

    if claim_fetch(slots) do
      timeout_ms = max(div(until_us - now_us(), 1_000), 1)
      chain_id = elem(plan.scope, 0)

      read = fn ->
        exit({:evidence, counted_read(route, chain_id, selector, timeout_ms, slots)})
      end

      :erlang.spawn_opt(read, [:monitor])
    end
  end

  defp counted_read(route, chain_id, selector, timeout_ms, slots) do
    read = proven_read(route, chain_id, :header, selector, timeout_ms, nil)

    with {:ok, json} <- read,
         {:verified, header} <- LogProof.verify_header(json),
         do: Cache.put_timestamp(chain_id, header)

    read
  after
    release_fetch(slots)
  end

  # A read still out at the deadline finishes on its own.
  defp collect_headers(reads, heads, _until_us) when map_size(reads) == 0, do: heads

  defp collect_headers(reads, heads, until_us) do
    receive do
      {:DOWN, ref, :process, _pid, reason} when is_map_key(reads, ref) ->
        {{_side, n, _role} = key, reads} = Map.pop(reads, ref)
        head = named_or_absent(read_result(reason), {:number, n})
        collect_headers(reads, Map.put(heads, key, head), until_us)
    after
      max(div(until_us - now_us(), 1_000), 0) -> heads
    end
  end

  # Requests share a fetch only within one routing scope: the same pin, failover, transport and
  # exclusions.
  defp share(%{opts: %RequestOptions{} = opts}),
    do:
      {opts.provider_override, opts.failover_on_override, opts.transport || :http,
       Enum.sort(opts.exclude_providers || [])}

  defp begin(scope, selectors, filter, candidates, share, last \\ [], slots \\ :client)

  defp begin({chain_id, _profile} = scope, selectors, filter, candidates, share, last, slots) do
    plan = %{
      scope: scope,
      share: share,
      slots: slots,
      disagreed: false,
      disputed: nil,
      backed: false,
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
          {:settled, evidence, source} ->
            settle(plan, selector, evidence, source)

          :missing ->
            fetch(plan, selector, filter, head, last)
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
        if claim_fetch(plan.slots) do
          %{scope: scope, candidates: candidates, slots: slots} = plan
          reads = {spares(selector, head), last}
          pid = spawn(fn -> own(scope, identity, subscriber, candidates, reads, slots) end)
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
  defp own(scope, {selector, fetch_scope} = identity, subscriber, candidates, reads, slots) do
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
    release_fetch(slots)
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
      spare: [],
      until_us: 0,
      header: nil,
      receipts: false,
      reads: %{}
    }

    until_us = now_us() + @wait_ms * 1_000
    routes = in_order(scope, routes(channel, rest, scope, selector, until_us), channel)
    # Routes in `last` are read after every other route: instance ids in their order, then
    # every route of a channel's operator, or of an unknown one, in route order.
    {channels, ids} = Enum.split_with(last, &is_struct(&1, Channel))
    shared? = &(channels != [] and &1.instance_id not in ids and not independent?(&1, channels))

    routes =
      Enum.reject(routes, &(&1.instance_id in ids or shared?.(&1))) ++
        for(id <- ids, r <- routes, r.instance_id == id, do: r) ++ Enum.filter(routes, shared?)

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

  defp unsettled(%{header: {header, _json}, subscribers: subscribers}),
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
  # stays credited to the route that named the hash. A header is kept only when nothing is cached
  # under its hash, so repeated reads of one block neither rewrite nor recount it.
  defp read_done(fetch, :header, {:ok, json}) do
    with {:verified, header} <- LogProof.verify_header(json),
         {true, _header} <- {LogEvidence.names?(fetch.selector, header), header} do
      fetch = %{fetch | header: {header, json}}

      case Cache.get(fetch.chain_id, header.hash) do
        {:verified, block, _supplier} ->
          {:done, fetch, {:verified, block}}

        cached ->
          if cached == nil, do: Cache.put_header(fetch.chain_id, header, fetch.route.instance_id)
          fetch = maybe_receipts(fetch, fetch.subscribers, header)

          if fetch.receipts do
            deliver(fetch.subscribers, fetch.selector, {:header, header}, fetch.route.instance_id)
            {:continue, fetch}
          else
            {:done, fetch, {:header, header}}
          end
      end
    else
      # A header of another block still dates the rows that name it.
      {false, header} ->
        Cache.put_timestamp(fetch.chain_id, header)
        {:done, fetch, {:unverified, :evidence_mismatch}}

      {:unverified, reason} ->
        {:done, fetch, {:unverified, reason}}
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
      not Enum.any?(subscribers, fn {_alias, f, _request} -> admits?(header, f) end) ->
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
  defp spawn_read(route, chain_id, kind, selector, timeout_ms, header) do
    :erlang.spawn_opt(
      fn ->
        exit({:evidence, proven_read(route, chain_id, kind, selector, timeout_ms, header)})
      end,
      [:monitor | heap(kind)]
    )
  end

  # Each spawned read ends in its own `exit/1`, which hands the result to its monitor.
  defp proven_read(route, chain_id, kind, selector, timeout_ms, header) do
    {result, response} = read(route, chain_id, kind, selector, timeout_ms)
    if response, do: Success.release_capacity(response, :log_evidence)
    prove(result, kind, header)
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
        {{:error, error_reason(error, ctx)}, nil}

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

  # A block the answer and its evidence disagree about is judged by the receipts of the block the
  # answer names there; a match on the answering operator's own evidence is cross-checked, and a
  # match on others' evidence needs the answering upstream to name each numbered block its rows
  # leave out. While a held answer's blocks are disputed and not disproven, an alternate settles
  # nothing unless it names each of them, by its rows or, where it has none, by its own header,
  # and is then judged against them; naming another block at any height, it settles nothing.
  defp settle(verdict, %{disputed: nil} = plan, rows, channel, until_us) do
    case disputes(verdict, plan, rows, channel, until_us) do
      {:disputed, blocks} -> dispute(blocks, plan, rows, {channel, until_us})
      {:settled, verdict} -> {named(verdict, plan, rows, channel, until_us), plan}
    end
  end

  defp settle(_verdict, %{disputed: disputed} = plan, rows, channel, until_us) do
    if independent?(SiblingLast.operator(channel), [disputed.operator]) and
         names_held?(disputed, plan, rows, channel, until_us) do
      backed = %{plan | selectors: disputed.selectors}

      verdict = LogEvidence.judge(backed.selectors, backed.results, backed.filter, rows)

      case omission(verdict, backed, rows, {channel, until_us}) do
        {:contradicted, _reason} = refused -> {refused, plan}
        {:unverified, :different_block} -> {{:unverified, :sources_disagree}, plan}
        {:disputed, _more} -> {{:unverified, :sources_disagree}, plan}
        _unrefuted -> {{:unverified, :sources_disagree}, %{backed | backed: true}}
      end
    else
      {{:unverified, :sources_disagree}, plan}
    end
  end

  defp names_held?(disputed, plan, rows, channel, until_us) do
    case LogEvidence.unbacked(disputed.blocks, rows) do
      :other ->
        false

      blocks ->
        route = if names_blocks?(plan, channel), do: channel

        Enum.all?(blocks, fn {n, hash} ->
          own_header(plan, {:number, n}, route, until_us) == hash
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

  defp disputes({:contradicted, :missing} = verdict, plan, rows, channel, until_us) do
    case LogEvidence.to_confirm(verdict, plan.selectors, plan.results, plan.filter, rows) do
      [] -> {:settled, verdict}
      blocks -> confirm(verdict, blocks, plan, channel, until_us)
    end
  end

  defp disputes(:matched, plan, _rows, channel, until_us), do: vouched(plan, channel, until_us)
  defp disputes(verdict, _plan, _rows, _channel, _until_us), do: {:settled, verdict}

  # An answer with no row in a numbered block names its block only through its own upstream's
  # header, read now: naming the evidence's block, that block's receipts refuse the answer, and
  # naming another, that block's receipts judge it. One block confirmed is enough to refuse the
  # answer, whatever its header names at the other. Without a header in time, or from a route the
  # profile keeps from headers, the answer is unverified.
  defp confirm(verdict, blocks, plan, channel, until_us) do
    route = if names_blocks?(plan, channel), do: channel

    read =
      for {selector, hash} <- blocks,
          do: {selector, hash, own_header(plan, selector, route, until_us)}

    others = for {s, hash, named} <- read, is_binary(named), named != hash, do: {s, named}

    if others == [] or Enum.any?(read, fn {_s, hash, named} -> named == hash end) do
      outcomes = for {_s, hash, named} <- read, do: if(named == hash, do: :same, else: named)
      {:settled, LogEvidence.confirmed(verdict, outcomes)}
    else
      {:disputed, for({s, named} <- others, do: {s, named, Map.get(plan.sources, s)})}
    end
  end

  defp own_header(plan, selector, %Channel{} = route, until_us) do
    if until_us > now_us() do
      case header_at(route, plan, selector, until_us) do
        {:error, :evidence_unavailable} -> :absent
        read -> read_hash(read, selector) || :none
      end
    else
      :none
    end
  end

  defp own_header(_plan, _selector, nil, _until_us), do: :none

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
          {:settled, evidence, source} ->
            settle(proving, selector, evidence, source)

          :missing ->
            fetch(proving, selector, proving.filter, head, others)
        end
      end)
      |> await(until_us)

    {verdict, proving} =
      proving.selectors
      |> LogEvidence.judge(proving.results, proving.filter, rows)
      |> prove_rows(proving, rows, until_us)

    held = %{proving | selectors: plan.selectors}

    case omission(verdict, proving, rows, {channel, until_us}) do
      {:contradicted, _reason} = refused ->
        {refused, held}

      {:unverified, :different_block} ->
        {{:unverified, :sources_disagree}, held_disputed(held, blocks, proving, channel)}

      {:disputed, more} ->
        named = Map.new(more, fn {s, hash, _instance} -> {s, {:hash, hash}} end)
        proving = %{proving | selectors: Enum.map(proving.selectors, &Map.get(named, &1, &1))}
        {{:unverified, :sources_disagree}, held_disputed(held, blocks ++ more, proving, channel)}

      _unrefuted ->
        backing(blocks, others, proving, held, {channel, until_us})
    end
  end

  # A log missing where the answer has no row refuses it only once its own upstream's header
  # names the block, as outside a dispute; naming another, that block is disputed too.
  defp omission({:contradicted, :missing} = verdict, plan, rows, {channel, until_us}) do
    case LogEvidence.to_confirm(verdict, plan.selectors, plan.results, plan.filter, rows) do
      [] ->
        verdict

      blocks ->
        case confirm(verdict, blocks, plan, channel, until_us) do
          {:settled, settled} -> settled
          disputed -> disputed
        end
    end
  end

  defp omission(verdict, _plan, _rows, _context), do: verdict

  # One header from a known operator that is neither the answering one's nor the other side's
  # backs a block when it names the answer's hash there. A route whose reads failed lately is
  # not asked. The reads start at once.
  defp backing(blocks, others, proving, held, {channel, until_us}) do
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

    plan =
      if backed?,
        do: %{proving | backed: true, disagreed: true},
        else: held_disputed(held, blocks, proving, channel)

    {{:unverified, :sources_disagree}, plan}
  end

  defp held_disputed(held, blocks, proving, channel) do
    disputed = %{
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

  # An upstream that answers its own header read with no block has not reached that block.
  defp named_or_absent({:error, :evidence_unavailable}, _selector), do: :absent
  defp named_or_absent(read, selector), do: read_hash(read, selector)

  # The hash of the verified header a read returned for the block `selector` names, or `nil`.
  defp read_hash(read, selector) do
    with {:ok, json} <- read,
         {:verified, header} <- LogProof.verify_header(json),
         true <- LogEvidence.names?(selector, header) do
      header.hash
    else
      _no_header -> nil
    end
  end

  defp outcome(nil, _hash), do: :none
  defp outcome(:absent, _hash), do: :absent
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

  # Usable routes outside `excluded`, in `in_order/3`'s order.
  defp other_routes(plan, selector, excluded, answering, until_us) do
    {first, rest} = plan.candidates
    routes = routes(first, rest, plan.scope, selector, until_us)
    in_order(plan.scope, Enum.reject(routes, &(&1.instance_id in excluded)), answering)
  end

  # Usable routes of known operators other than those of the `answered` channels.
  defp third_routes(plan, selector, answered, answering, until_us) do
    plan
    |> other_routes(selector, [], answering, until_us)
    |> Enum.filter(&independent?(&1, answered))
  end

  # The operator of each instance the evidence may have come from: the answering channels and
  # the routes the proof reads from. Evidence a cache holds from an instance outside them is
  # unattributed.
  defp source_operators(plan, answered, numbers, until_us) do
    routes = other_routes(plan, {:number, Enum.max(numbers)}, [], hd(answered), until_us)
    Map.new(answered ++ routes, &{&1.instance_id, SiblingLast.operator(&1)})
  end

  # Whether a route, or an operator, is independent of the `answered` channels or operators: of
  # a known operator none of them has, when every one of theirs is known.
  defp independent?(%Channel{} = route, answered),
    do: independent?(SiblingLast.operator(route), answered)

  defp independent?(operator, answered) do
    answered = Enum.map(answered, &operator_of/1)
    operator not in [nil, :unattributed] and nil not in answered and operator not in answered
  end

  defp operator_of(%Channel{} = channel), do: SiblingLast.operator(channel)
  defp operator_of(operator), do: operator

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

  # Wide answers' proofs hold at most `@max_proof_fetches` of the node's fetch slots for evidence,
  # which carries receipts, so the checks of one- and two-block answers always have the rest.
  # Their header reads outside it are small and count only against `@max_proof_headers` of their
  # own. Without a free slot a proof's read waits for one until the proof's deadline.
  defp claim_fetch(:client), do: claim(:fetches, @max_fetches)

  defp claim_fetch({kind, until_us} = slots) do
    cond do
      claim_slot(kind) ->
        true

      now_us() + @proof_poll_ms * 1_000 >= until_us ->
        false

      true ->
        Process.sleep(@proof_poll_ms)
        claim_fetch(slots)
    end
  end

  defp claim_slot(:proof) do
    cond do
      not claim(:proof_fetches, @max_proof_fetches) ->
        false

      claim(:fetches, @max_fetches) ->
        true

      true ->
        release(:proof_fetches)
        false
    end
  end

  defp claim_slot(:proof_header), do: claim(:proof_headers, @max_proof_headers)

  defp header_slots({:proof, until_us}), do: {:proof_header, until_us}
  defp header_slots(slots), do: slots

  defp claim(key, limit) do
    if :ets.update_counter(@table, key, {2, 1}, {key, 0}) > limit do
      release(key)
      false
    else
      true
    end
  rescue
    ArgumentError -> false
  end

  defp release_fetch(:client), do: release(:fetches)

  defp release_fetch({:proof, _until_us}) do
    release(:proof_fetches)
    release(:fetches)
  end

  defp release_fetch({:proof_header, _until_us}), do: release(:proof_headers)

  defp release(key) do
    :ets.update_counter(@table, key, {2, -1, 0, 0}, {key, 0})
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
