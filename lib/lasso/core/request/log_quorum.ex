defmodule Lasso.RPC.LogQuorum do
  @moduledoc """
  The shell's side of the log quorum, for observation only. With `:lasso, :log_quorum` set to
  `:observe`, a client's numeric range of three or more blocks on a `verify_logs: full` chain
  is also sent to a peer of another operator, and the two answers are compared once the client
  has its own. A watcher started beside the lane's first send does all of it: a helper it owns
  picks, admits and sends the peer on a send budget and deadline of its own, the request hands
  the watcher the answer it served in one message, and the watcher waits for the peer, has
  `LogEvidence.prove/5` read the blocks that differ and reports the verdict. The request never
  waits for the watcher or hears from it, so its answer, its time and its own budget are those
  without the comparison.
  """

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.Core.Transport.{UpstreamAdmission, UpstreamResponse}
  alias Lasso.RPC.{ChainState, Channel, LogEvidence, ProviderCapacity}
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
  request. It monitors the request until `served/2` names the answer the client got, or the
  request ends without one.
  """
  @spec watch(map(), module() | nil) :: pid()
  def watch(walk, adapter) do
    request = self()
    spawn(fn -> observe(walk, adapter, request) end)
  end

  @doc "Hands the watcher the attempt the client was served, or nil for none. Never waits."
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
      chosen: nil,
      ctx: ctx,
      lane: nil,
      peer: nil,
      seen: nil,
      served_at: nil,
      deadline: nil,
      timer: nil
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
        state |> lane(channel, success) |> next()

      {:DOWN, ^request, :process, _pid, _reason} ->
        state |> lane(nil, nil) |> next()

      {:chose, ^ref, channel} ->
        await(%{state | chosen: channel})

      {^ref, result} ->
        state |> peer(take(state.helper, result)) |> next()

      {:DOWN, ^helper, :process, _pid, _reason} ->
        state |> peer(:lost) |> next()
    after
      wait_ms(state.timer) -> next(state)
    end
  end

  defp refs(%{ref: ref, monitor: monitor}), do: {ref, monitor}
  defp refs(nil), do: {make_ref(), make_ref()}

  defp wait_ms(nil), do: :infinity
  defp wait_ms(until), do: max(div(until - now_us() + 999, 1_000), 0)

  # The wait and the proof count from the moment the client has its answer.
  defp lane(state, %Channel{} = channel, %Success{raw_bytes: raw} = success)
       when is_binary(raw) do
    %{wait_us: wait, proof_us: proof} = @settings
    now = now_us()
    deadline = now + wait + proof + 2 * @margin_us
    answer = {:answer, 1, blocks(success), operator(channel)}
    quorum = Quorum.lane(state.quorum, answer, :winner, now, deadline)
    %{state | quorum: quorum, lane: {channel, raw}, served_at: now, deadline: deadline}
  end

  defp lane(state, _channel, _success) do
    failed = {:failed, %{reply: :none, cancel: :winner, ending: :none, sent: true}}
    %{state | quorum: Quorum.lane(state.quorum, failed, :none, 0, 0)}
  end

  defp peer(state, {:ok, {:sent, outcome, walk}}) do
    {observed, report, settled} = Shell.settle_attempt(outcome, walk)
    us = round(Ending.latency_ms(observed.ending) * 1_000)
    state = %{state | helper: nil}

    case report.disposition do
      :ok ->
        %{decision: {:ok, %Success{raw_bytes: raw} = success}} = settled.attempt
        seen = seen(walk.channel, :answered, us, byte_size(raw))
        answer = {:answer, 2, blocks(success), operator(walk.channel)}
        quorum = Quorum.peer(state.quorum, answer)
        %{state | quorum: quorum, seen: seen, peer: {{walk.channel, raw}, outcome}}

      _failed ->
        Capacity.release(outcome, :log_quorum_peer_failed)
        seen = seen(walk.channel, {:failed, category(settled, report)}, us, 0)
        %{state | quorum: Quorum.peer(state.quorum, {:failed, 2}), seen: seen}
    end
  end

  defp peer(state, {:ok, {:refused, reason}}),
    do: %{
      state
      | helper: nil,
        quorum: Quorum.peer(state.quorum, {:unavailable, {:peer_refused, reason}})
    }

  defp peer(state, :lost) do
    seen = seen(state.chosen, :lost, now_us() - state.sent_at, 0)
    %{state | helper: nil, quorum: Quorum.peer(state.quorum, {:failed, 2}), seen: seen}
  end

  defp next(%{quorum: quorum, deadline: deadline} = state) do
    now = now_us()

    case Quorum.decide(quorum, now, deadline || now) do
      {quorum, :hold} ->
        await(%{state | quorum: quorum, timer: nil})

      {quorum, {:hold, until}} ->
        await(%{state | quorum: quorum, timer: until})

      {quorum, {:prove, blocks, until}} ->
        next(%{state | quorum: Quorum.proven(quorum, prove(state, blocks, until))})

      {quorum, {:finish, _reply, _cancel, _ending, verdict}} ->
        finish(%{state | quorum: quorum}, verdict)
    end
  end

  defp prove(%{ctx: ctx, lane: lane, peer: {peer, _outcome}}, blocks, until),
    do: LogEvidence.prove(ctx, %{lane: lane, peer: peer}, hd(ctx.params), blocks, until)

  defp finish(state, verdict) do
    now = now_us()

    seen =
      if state.helper do
        :ok = cancel(state.helper)
        seen(state.chosen, :cut, now - state.sent_at, 0)
      else
        state.seen
      end

    with {_peer, outcome} <- state.peer, do: Capacity.release(outcome, :log_quorum_compared)
    wait_us = if state.served_at, do: now - state.served_at, else: 0
    lane = with {channel, _raw} <- state.lane, do: channel
    report(verdict, Quorum.report(state.quorum), lane, seen, state.ctx, wait_us)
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
  Who runs an upstream: a known vendor, else the host's last two labels, erring towards "the
  same" so one company never passes for two. An IP stays whole and a single-label host counts
  with its port, so two self-hosted nodes stay distinct. Nil without a URL.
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
  # demote for this method, through a closed circuit, the peer's own send budget and provider
  # capacity, and holds that capacity only for its send. It notes the channel it chose as soon
  # as it has one, and reports `{:sent, outcome, walk}` or `{:refused, reason}`.
  defp open(walk, adapter), do: start(&send_peer(walk, adapter, &1, &2))

  defp send_peer(%{channel: lane, rest: rest} = walk, adapter, guard, note) do
    with :ok <- check(UpstreamAdmission.half_free?(), :node_busy),
         :ok <- check(lane.transport == :http, :lane_websocket),
         {:ok, channel, peer_rest} <- pick(rest, walk.ctx, candidate(lane), @peer_tries),
         :ok <- note.(channel),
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
          Shell.run_attempt(peer)
        after
          ProviderCapacity.release(lease)
        end

      # A cancelled attempt lets go of its own bytes rather than deliver them.
      if RequestOwner.shutdown_requested?() do
        Capacity.release(outcome, :log_quorum_cancelled)
        exit(:shutdown)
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

  defp pick(%CandidateCursor{} = cursor, ctx, lane, tries) when tries > 0 do
    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, rest} ->
        if Quorum.eligible?(lane, candidate(channel)) and
             not Shell.learned_method_refused?(ctx, channel),
           do: {:ok, channel, rest},
           else: pick(rest, ctx, lane, tries - 1)

      _done_or_stale ->
        {:refused, :no_peer}
    end
  end

  defp pick(_source, _ctx, _lane, _tries), do: {:refused, :no_peer}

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

  @doc """
  Starts `fun` in a monitored, never-linked helper guarded by the calling process. `fun` gets
  the guard and a function that sends `{:chose, ref, channel}` ahead of the result. The helper
  sends `{ref, result}` to an alias of the caller and exits once the caller has taken the
  result's bytes. Once `cancel/1` drops the alias, nothing the helper sends can arrive.
  """
  @spec start((ExecutionScope.CallerGuard.t(), (Channel.t() -> :ok) -> term())) :: map()
  def start(fun) do
    owner = self()
    ref = make_ref()
    to = :erlang.alias()

    {pid, monitor} =
      spawn_monitor(fn ->
        guard = ExecutionScope.open(ExecutionScope.monitored(self(), owner))
        note = fn channel -> send(to, {:chose, ref, channel}) && :ok end
        deliver(fun.(guard, note), owner, to, ref)
      end)

    %{pid: pid, monitor: monitor, ref: ref, alias: to}
  end

  # The attempt hands its bytes to the caller; the helper takes them back, so they return if it
  # is stopped before the caller takes them.
  defp deliver(result, owner, to, ref) do
    _ = Capacity.transfer(outcome(result), self())
    monitor = Process.monitor(owner)
    send(to, {ref, result})

    receive do
      {:response_capacity_received, ^ref} -> :ok
      {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
    end
  end

  # Takes a delivered result's bytes and lets the helper exit; bytes that cannot move read as a
  # crash.
  defp take(%{pid: pid, monitor: monitor, ref: ref, alias: to}, result) do
    :erlang.unalias(to)

    taken =
      case Capacity.transfer(outcome(result), self()) do
        :ok ->
          {:ok, result}

        {:error, _reason} ->
          Capacity.release(outcome(result), :handoff_failed)
          :lost
      end

    send(pid, {:response_capacity_received, ref})
    Process.demonitor(monitor, [:flush])
    taken
  end

  defp outcome({:sent, outcome, _peer}), do: outcome
  defp outcome(_result), do: nil

  @doc "Stops a helper and drops its result; bytes it still holds return when it exits."
  @spec cancel(map()) :: :ok
  def cancel(%{pid: pid, monitor: monitor, ref: ref, alias: to}) do
    :erlang.unalias(to)
    Process.exit(pid, :shutdown)
    Process.demonitor(monitor, [:flush])

    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, _result} -> flush(ref)
      {:chose, ^ref, _channel} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp seen(channel, result, us, bytes) do
    %{
      provider: channel && channel.provider_id,
      operator: channel && label(operator(channel)),
      result: result,
      us: us,
      bytes: bytes
    }
  end

  @doc """
  Reports a finished comparison as one `[:lasso, :rpc, :log_quorum]` event. It names
  providers, known vendors and block numbers, never hosts, filter contents, addresses or answer
  rows.
  """
  @spec report(term(), list(), Channel.t() | nil, map() | nil, map(), non_neg_integer()) :: :ok
  def report(verdict, differences, lane, peer, ctx, wait_us) do
    {verdict, reason} = split(verdict)
    head = if differences != [], do: head(ctx.chain_id)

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

    lane = lane && %{provider: lane.provider_id, operator: label(operator(lane))}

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
      sends: if(peer, do: 1, else: 0),
      proof_reads: 0
    }

    metadata = Map.merge(report, %{chain_id: ctx.chain_id, profile: ctx.effective_profile})
    :telemetry.execute([:lasso, :rpc, :log_quorum], measurements, metadata)
  end

  defp split({tag, reason}), do: {tag, reason}
  defp split(tag), do: {tag, nil}

  defp head(chain_id) do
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
