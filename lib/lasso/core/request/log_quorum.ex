defmodule Lasso.RPC.LogQuorum do
  @moduledoc """
  The shell's side of the log quorum, for observation only. With `:lasso, :log_quorum` set to
  `:observe`, a client's numeric range of three or more blocks on a `verify_logs: full` chain
  is also sent to a peer of another operator, and the two answers are compared after the
  runner finishes. A watcher started beside the lane's first send does all of it: a helper it
  owns picks, admits and sends the peer on a send budget and deadline of its own, the runner
  hands the watcher the attempt it selected in one message, and the watcher waits for the peer,
  has `LogEvidence.prove/5` read the blocks that differ and reports the verdict. The runner
  never waits for the watcher or hears from it.

  The peer's outcome leaves breakers, probes, rankings and provider knowledge as they were: a
  send no client asked for does not change where clients go. At most `:log_quorum_max`
  comparisons (default 4) run on a node at once, and an answer over `:log_quorum_max_bytes`
  (default 4 MiB) is not compared.
  """

  require Logger

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.{UpstreamAdmission, UpstreamResponse}
  alias Lasso.RPC.{ChainState, Channel, LogEvidence, ProviderCapacity, RequestContext}
  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.{CandidateCursor, SiblingLast}
  alias LassoCore.{Budget, Ending}
  alias LassoCore.Engine.Quorum

  @settings %{
    wait_us: 500_000,
    proof_us: 500_000,
    prove_max: 8,
    on_dispute: :error,
    observe: true
  }

  # Candidates looked at for a peer before the comparison is refused.
  @peer_tries 4

  @margin_us 50_000

  @table :lasso_log_quorum

  @doc false
  @spec create_table!() :: atom()
  def create_table!,
    do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

  @doc "Whether a request is one the comparison observes."
  @spec observed?(map()) :: boolean()
  def observed?(%{method: "eth_getLogs"} = ctx) do
    with :observe <- Application.get_env(:lasso, :log_quorum, :off),
         %{request_origin: :client, provider_override: nil, batch_item?: false} <- ctx.opts,
         true <- LogEvidence.enabled?() and LogEvidence.level(ctx) == "full",
         {from, to} when to - from >= 2 <- range(ctx) do
      true
    else
      _unobserved -> false
    end
  end

  def observed?(_ctx), do: false

  defp range(%{prepared_request: %{log_filter: %{block: {:range, from, to}}}})
       when is_integer(from) and is_integer(to),
       do: {from, to}

  defp range(_ctx), do: nil

  @doc """
  Starts the watcher beside the lane's first send, neither linked to nor monitored by the
  request, when a comparison slot is free; over the cap it starts nothing and counts one
  `[:lasso, :rpc, :log_quorum, :full]`. The watcher monitors the request until `served/2`
  names the attempt the runner selected, or until the request ends or passes its deadline.
  """
  @spec watch(map(), module() | nil) :: pid() | nil
  def watch(%{ctx: ctx} = walk, adapter) do
    request = self()

    case claim() do
      {:ok, slot} ->
        # The selection and the source the cursor came from are spent; only `rest` is read.
        walk = %{walk | selection: nil, source: nil}

        pid =
          spawn(fn ->
            Process.set_label({__MODULE__, :watcher})
            run(fn -> observe(walk, adapter, request) end)
          end)

        :ets.update_element(@table, slot, {2, pid})
        pid

      :full ->
        :telemetry.execute([:lasso, :rpc, :log_quorum, :full], %{count: 1}, %{
          chain_id: ctx.chain_id
        })

        nil
    end
  end

  # A slot names its watcher, or the request while the watcher starts, and is free once that
  # process has ended: slots are reclaimed when the cap is reached.
  defp claim do
    slot = make_ref()
    :ets.insert(@table, {slot, self()})

    if full?() and swept_full?() do
      :ets.delete(@table, slot)
      :full
    else
      {:ok, slot}
    end
  end

  defp full?, do: :ets.info(@table, :size) > Application.get_env(:lasso, :log_quorum_max, 4)

  defp swept_full? do
    for {slot, pid} <- :ets.tab2list(@table),
        not Process.alive?(pid),
        do: :ets.delete(@table, slot)

    full?()
  end

  # Failures are logged by module only: a crash report would print the walk, and with it the
  # upstream's URL.
  defp run(fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Log quorum watcher failed: #{inspect(error.__struct__)}")
      :failed
  catch
    kind, _reason ->
      Logger.warning("Log quorum watcher failed: #{kind}")
      :failed
  end

  @doc "Hands the watcher the attempt the runner selected, or nil for none. Never waits."
  @spec served(pid() | term(), map() | nil) :: :ok
  def served(watcher, %{decision: {:ok, %Success{} = success}, channel: %Channel{} = channel})
      when is_pid(watcher) do
    send(watcher, {:served, channel, success})
    :ok
  end

  def served(watcher, _none) when is_pid(watcher) do
    send(watcher, {:served, nil, nil})
    :ok
  end

  def served(_unwatched, _attempt), do: :ok

  defp observe(%{ctx: ctx} = walk, adapter, request) do
    quorum = @settings |> Quorum.new() |> Quorum.start(range(ctx)) |> Quorum.peer(:pending)

    await(%{
      quorum: quorum,
      request: Process.monitor(request),
      helper: open(own_budget(walk), adapter),
      sent_at: now_us(),
      sent: false,
      chosen: nil,
      ctx: ctx,
      lane: nil,
      peer: nil,
      seen: nil,
      served_at: nil,
      deadline: nil,
      timer: RequestContext.deadline_us(ctx) + @margin_us
    })
  end

  # The peer sends on a budget of its own, as long as the request's and counted from now.
  defp own_budget(%{ctx: %{request: %{budget: budget} = request} = ctx} = walk) do
    %{original_timeout_ms: timeout, execution_safety: safety, classified_by: by} = budget
    own = Budget.new(timeout, {safety, by}, :none, budget.execution_nonce)
    own = %{own | deadline_us: now_us() - ctx.started_at_us + own.deadline_us}
    %{walk | ctx: %{ctx | request: %{request | budget: own}}}
  end

  defp await(%{request: request} = state) do
    {ref, helper} = refs(state.helper)

    receive do
      {:served, channel, success} ->
        Process.demonitor(request, [:flush])
        %{state | request: nil} |> lane(channel, success) |> next()

      {:DOWN, ^request, :process, _pid, _reason} ->
        %{state | request: nil} |> lane(nil, nil) |> next()

      {:chose, ^ref, channel} ->
        await(%{state | chosen: channel})

      {:sending, ^ref} ->
        await(%{state | sent: true})

      {^ref, result} ->
        Process.demonitor(helper, [:flush])
        state |> peer(result) |> next()

      {:DOWN, ^helper, :process, _pid, _reason} ->
        state |> peer(:lost) |> next()
    after
      wait_ms(state.timer) -> expire(state)
    end
  end

  defp refs(%{ref: ref, monitor: monitor}), do: {ref, monitor}
  defp refs(nil), do: {make_ref(), make_ref()}

  defp wait_ms(nil), do: :infinity
  defp wait_ms(until), do: max(div(until - now_us() + 999, 1_000), 0)

  # Past the request's own deadline without a handoff, the lane counts as failed.
  defp expire(%{request: nil} = state), do: next(state)

  defp expire(%{request: request} = state) do
    Process.demonitor(request, [:flush])
    %{state | request: nil} |> lane(nil, nil) |> next()
  end

  # The wait and the proof count from the handoff. Answers are parsed only once both are held.
  defp lane(state, %Channel{} = channel, %Success{raw_bytes: raw} = success)
       when is_binary(raw) do
    %{wait_us: wait, proof_us: proof} = @settings
    now = now_us()
    deadline = now + wait + proof + 2 * @margin_us
    state = %{state | lane: {channel, success}, served_at: now, deadline: deadline}
    state = %{state | quorum: lane_answer(state, :unreadable)}
    if large?(raw), do: too_large(%{state | lane: {channel, nil}}), else: compare(state)
  end

  defp lane(state, _channel, _success) do
    failed = {:failed, %{reply: :none, cancel: :winner, ending: :none, sent: true}}
    %{state | quorum: Quorum.lane(state.quorum, failed, :none, 0, 0)}
  end

  defp lane_answer(%{lane: {channel, _success}} = state, blocks),
    do:
      Quorum.lane(
        state.quorum,
        {:answer, 1, blocks, operator(channel)},
        :winner,
        state.served_at,
        state.deadline
      )

  defp compare(%{lane: {_, %Success{} = lane}, peer: {channel, %Success{} = peer, _}} = state) do
    quorum = lane_answer(state, blocks(lane))
    %{state | quorum: Quorum.peer(quorum, {:answer, 2, blocks(peer), operator(channel)})}
  end

  defp compare(state), do: state

  # An answer over the size limit is let go as it arrives, and neither side is compared.
  defp large?(raw),
    do: byte_size(raw) > Application.get_env(:lasso, :log_quorum_max_bytes, 4_194_304)

  defp too_large(state),
    do: %{state | quorum: Quorum.peer(state.quorum, {:unavailable, :too_large})}

  defp peer(state, {:sent, outcome, walk}) do
    {observed, report, settled} = Shell.settle_observation(outcome, walk)
    us = round(Ending.latency_ms(observed.ending) * 1_000)
    state = %{state | helper: nil}

    case report.disposition do
      :ok ->
        %{decision: {:ok, %Success{raw_bytes: raw} = success}} = settled.attempt
        state = %{state | seen: seen(walk.channel, :answered, us, byte_size(raw), state.ctx)}

        if large?(raw) do
          Capacity.release(outcome, :log_quorum_too_large)
          too_large(state)
        else
          compare(%{state | peer: {walk.channel, success, outcome}})
        end

      _failed ->
        Capacity.release(outcome, :log_quorum_peer_failed)
        seen = seen(walk.channel, {:failed, category(settled, report)}, us, 0, state.ctx)
        %{state | quorum: Quorum.peer(state.quorum, {:failed, 2}), seen: seen}
    end
  end

  defp peer(state, {:refused, reason}),
    do: %{
      state
      | helper: nil,
        quorum: Quorum.peer(state.quorum, {:unavailable, {:peer_refused, reason}})
    }

  defp peer(state, :lost) do
    seen = seen(state.chosen, :lost, now_us() - state.sent_at, 0, state.ctx)
    %{state | helper: nil, quorum: Quorum.peer(state.quorum, {:failed, 2}), seen: seen}
  end

  defp next(%{quorum: quorum, deadline: deadline} = state) do
    now = now_us()

    case Quorum.decide(quorum, now, deadline || now) do
      {quorum, :hold} ->
        await(%{state | quorum: quorum})

      {quorum, {:hold, until}} ->
        await(%{state | quorum: quorum, timer: until})

      {quorum, {:prove, blocks, until}} ->
        next(%{state | quorum: Quorum.proven(quorum, prove(state, blocks, until))})

      {quorum, {:finish, _reply, _cancel, _ending, verdict}} ->
        finish(%{state | quorum: quorum}, verdict)
    end
  end

  defp prove(%{ctx: ctx, lane: {lane, lane_answer}, peer: {peer, answer, _}}, blocks, until),
    do:
      LogEvidence.prove(
        ctx,
        %{lane: {lane, lane_answer.raw_bytes}, peer: {peer, answer.raw_bytes}},
        hd(ctx.params),
        blocks,
        until
      )

  # A peer still sending is left to end on its own: its attempt stops once the watcher is gone.
  defp finish(state, verdict) do
    now = now_us()

    seen =
      if state.helper do
        :ok = drain(state.helper)
        seen(state.chosen, :cut, now - state.sent_at, 0, state.ctx)
      else
        state.seen
      end

    with {_peer, _answer, outcome} <- state.peer,
         do: Capacity.release(outcome, :log_quorum_compared)

    wait_us = if state.served_at, do: now - state.served_at, else: 0
    lane = with {channel, _answer} <- state.lane, do: channel
    sends = if state.sent, do: 1, else: 0
    report(verdict, Quorum.report(state.quorum), lane, seen, state.ctx, wait_us, sends)
  end

  defp drain(%{ref: ref, monitor: monitor}) do
    receive do
      {^ref, {:sent, outcome, walk}} ->
        Process.demonitor(monitor, [:flush])
        Shell.settle_observation(outcome, walk)
        Capacity.release(outcome, :log_quorum_cut)
        :ok
    after
      0 -> :ok
    end
  end

  defp blocks(%Success{log_filter_check: :matched, raw_bytes: raw}) when is_binary(raw) do
    case UpstreamResponse.parse_unary(raw, nil, true) do
      {:ok, %{log_blocks: blocks}} when is_list(blocks) -> blocks
      _unread -> :unreadable
    end
  end

  defp blocks(_unchecked), do: :unreadable

  defp now_us, do: System.monotonic_time(:microsecond)

  @doc """
  Who runs an upstream, inferred from a known vendor or else the endpoint's host: its last two
  labels, erring towards "the same" so one company never passes for two. An IP stays whole and
  a single-label host counts with its port. Separate hostnames alone don't establish separate
  operators. Nil without a URL.
  """
  @spec operator(Channel.t()) :: term()
  def operator(%Channel{} = channel) do
    case SiblingLast.vendor_group(channel) do
      nil -> channel |> url() |> host_operator()
      vendor -> {:vendor, vendor}
    end
  end

  defp url(%Channel{template_provider_config: config, transport: transport})
       when is_map(config) do
    if transport == :ws,
      do: Map.get(config, :ws_url),
      else: Map.get(config, :url) || Map.get(config, :http_url)
  end

  defp url(_channel), do: nil

  defp host_operator(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" ->
        host = String.downcase(host)

        cond do
          match?({:ok, _}, :inet.parse_address(String.to_charlist(host))) -> {:host, host}
          not String.contains?(host, ".") -> {:host, host, port}
          true -> {:host, host |> String.split(".") |> Enum.take(-2) |> Enum.join(".")}
        end

      _no_host ->
        nil
    end
  end

  defp host_operator(_url), do: nil

  # The helper takes the next candidate `Quorum.eligible?/2` admits that the lane would not
  # demote for this method and whose tracked head isn't below the range's end, through a closed
  # circuit, the peer's own send budget and provider capacity, and holds that capacity only for
  # its send. It notes the channel it chose and the moment it sends, and reports
  # `{:sent, outcome, walk}` or `{:refused, reason}`.
  defp open(walk, adapter), do: start(&send_peer(walk, adapter, &1, &2))

  defp send_peer(%{channel: lane, rest: rest, ctx: ctx} = walk, adapter, guard, note) do
    {_from, to} = range(ctx)

    with :ok <- check(UpstreamAdmission.half_free?(), :node_busy),
         :ok <- check(lane.transport == :http, :lane_websocket),
         {:ok, channel, peer_rest} <- pick(rest, ctx, candidate(lane), to, @peer_tries, :no_peer),
         :ok <- note.({:chose, channel}),
         peer = %{
           walk
           | channel: channel,
             source: peer_rest,
             rest: peer_rest,
             passed_over: [],
             guard: guard
         },
         {:ok, peer} <- admit(peer),
         {:ok, peer, deadline} <- reserve(peer),
         {:ok, lease} <- capacity(adapter, peer),
         {:ok, peer} <- activate(peer, deadline, lease) do
      outcome =
        try do
          :ok = note.(:sending)
          Shell.run_attempt(peer)
        after
          ProviderCapacity.release(lease)
        end

      {:sent, outcome, peer}
    end
  end

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:refused, reason}

  defp candidate(channel),
    do: %{
      provider: channel.provider_id,
      operator: operator(channel),
      transport: channel.transport,
      budget: budget(channel.template_provider_config)
    }

  defp budget(%{} = config),
    do: if(Map.get(config, :request_budget, config["request_budget"]), do: :declared, else: :none)

  defp budget(_config), do: :none

  defp pick(%CandidateCursor{} = cursor, ctx, lane, to, tries, refusal) when tries > 0 do
    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, rest} ->
        cond do
          not Quorum.eligible?(lane, candidate(channel)) or
              Shell.learned_method_refused?(ctx, channel) ->
            pick(rest, ctx, lane, to, tries - 1, refusal)

          behind?(head(ctx.chain_id, channel, to)) ->
            pick(rest, ctx, lane, to, tries - 1, :behind)

          true ->
            {:ok, channel, rest}
        end

      _done_or_stale ->
        {:refused, refusal}
    end
  end

  defp pick(_source, _ctx, _lane, _to, _tries, refusal), do: {:refused, refusal}

  defp behind?(head), do: is_integer(head) and head < 0

  # A side's tracked head relative to the range's end, or `:unknown`.
  defp head(chain_id, %Channel{instance_id: instance}, to) when is_binary(instance) do
    case ChainState.provider_height(chain_id, instance) do
      {:ok, height, _at} -> height - to
      _unknown -> :unknown
    end
  end

  defp head(_chain_id, _channel, _to), do: :unknown

  defp admit(peer) do
    case Shell.admit_peer(peer) do
      {:ok, peer} -> {:ok, peer}
      {:error, _reason} -> {:refused, :peer_circuit}
      {:rejected, _kind} -> {:refused, :peer_params}
    end
  end

  defp reserve(%{ctx: %{request: %{budget: budget} = request} = ctx} = peer) do
    with {:ok, {instance, transport}, now, fallback} <- Shell.reservation(peer),
         {:ok, budget} <- Budget.admit_candidate(budget, now),
         {:ok, budget, timeout} <-
           Budget.reserve_dispatch(budget, instance, transport, now, fallback) do
      ctx = %{ctx | request: %{request | budget: budget}}
      {:ok, %{peer | ctx: ctx}, Budget.attempt_deadline_us(budget, now, timeout)}
    else
      {:error, reason} when is_atom(reason) -> {:refused, reason}
      _refused -> {:refused, :peer_budget}
    end
  end

  defp capacity(adapter, peer) do
    case Shell.dispatch_capacity(adapter, peer) do
      {:ok, lease} -> {:ok, lease}
      _denied -> {:refused, :provider_capacity}
    end
  end

  defp activate(peer, deadline, lease) do
    case Shell.activate(deadline, peer) do
      {:ok, peer} ->
        {:ok, peer}

      {:error, _walk} ->
        ProviderCapacity.release(lease)
        {:refused, :breaker_receipt_stale}
    end
  end

  # Runs `fun` in a monitored, never-linked helper guarded by the watcher, so its attempt stops
  # once the watcher is gone. Nothing signals the helper, so its capacity lease is always
  # released. `fun` gets the guard and a function that sends `{:chose, ref, channel}` or
  # `{:sending, ref}` ahead of the result `{ref, result}`; a helper that fails reports `:lost`.
  defp start(fun) do
    owner = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.set_label({__MODULE__, :peer})
        guard = ExecutionScope.open(ExecutionScope.monitored(self(), owner))

        note = fn
          {:chose, channel} -> send(owner, {:chose, ref, channel}) && :ok
          :sending -> send(owner, {:sending, ref}) && :ok
        end

        result =
          case run(fn -> fun.(guard, note) end) do
            :failed -> :lost
            result -> result
          end

        send(owner, {ref, result})
      end)

    %{pid: pid, monitor: monitor, ref: ref}
  end

  defp seen(channel, result, us, bytes, ctx) do
    %{
      provider: channel && channel.provider_id,
      operator: channel && label(operator(channel)),
      head: side_head(ctx, channel),
      result: result,
      us: us,
      bytes: bytes
    }
  end

  defp side_head(ctx, channel) do
    {_from, to} = range(ctx)
    head(ctx.chain_id, channel, to)
  end

  @doc """
  Reports a finished comparison as one `[:lasso, :rpc, :log_quorum]` event. It names
  providers, known vendors and block numbers, never hosts, filter contents, addresses or answer
  rows. `sends` counts the peer dispatches that started.
  """
  @spec report(term(), list(), Channel.t() | nil, map() | nil, map(), non_neg_integer(), 0 | 1) ::
          :ok
  def report(verdict, differences, lane, peer, ctx, wait_us, sends) do
    {verdict, reason} = split(verdict)
    head = if differences != [], do: consensus(ctx.chain_id)

    differences =
      Enum.map(differences, fn {number, kind, {lane_proof, peer_proof}} ->
        %{
          block: number,
          kind: kind,
          behind_head: head && head - number,
          lane: lane_proof,
          peer: peer_proof
        }
      end)

    lane =
      lane &&
        %{
          provider: lane.provider_id,
          operator: label(operator(lane)),
          head: side_head(ctx, lane)
        }

    report = %{
      verdict: verdict,
      reason: reason,
      lane: lane,
      peer: peer,
      differences: differences,
      disproven: disproven(differences, lane, peer)
    }

    measurements = %{
      count: 1,
      wait_us: wait_us,
      peer_us: (peer && peer.us) || 0,
      peer_bytes: (peer && peer.bytes) || 0,
      sends: sends
    }

    metadata = Map.merge(report, %{chain_id: ctx.chain_id, profile: ctx.effective_profile})
    :telemetry.execute([:lasso, :rpc, :log_quorum], measurements, metadata)
  end

  defp split({tag, reason}), do: {tag, reason}
  defp split(tag), do: {tag, nil}

  defp consensus(chain_id) do
    case ChainState.consensus_height(chain_id) do
      {:ok, height} -> height
      _unknown -> nil
    end
  end

  defp disproven(differences, lane, peer) do
    for {side, %{provider: provider}} <- [lane: lane, peer: peer],
        Enum.any?(differences, &(Map.fetch!(&1, side) == :contradicted)),
        do: provider
  end

  # Hosts, ports and addresses stay out of reports: a vendor is named, any other operator is not.
  defp label({:vendor, vendor}), do: to_string(vendor)
  defp label(_operator), do: :unknown

  defp category(peer, report) do
    case Shell.translate_failure(peer, false, report.details) do
      {:ok, :upstream, %{data: %{max_block_range: _}}} -> :log_range_limit
      {_kind, %{category: category}} -> category
      {:ok, _source, %{category: category}} -> category
      _other -> :upstream_failure
    end
  end
end
