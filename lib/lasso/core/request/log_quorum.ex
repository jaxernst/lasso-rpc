defmodule Lasso.RPC.LogQuorum do
  @moduledoc """
  The shell's side of `settle: {:log_quorum, settings}`, for observation only. With
  `:lasso, :log_quorum` set to `:observe`, a client's numeric range of three or more blocks on a
  `verify_logs: full` chain also goes to a peer of another operator, and the caller is still
  served the lane's answer. The peer stays outside the request: the lane's walk keeps its own
  candidates, budget and ledger, and the peer is chosen, admitted and sent in a monitored,
  never-linked helper that hands its bytes to the request process, where every effect of its
  outcome runs.
  """

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.{ChainState, Channel, LogEvidence, ProviderCapacity}
  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.{CandidateCursor, SiblingLast}
  alias LassoCore.Budget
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

  @doc "The quorum policy, start event and context for a request under observation, or nil."
  @spec engage(map(), map()) :: {map(), tuple(), map()} | nil
  def engage(%{method: "eth_getLogs"} = ctx, policy) do
    with :observe <- Application.get_env(:lasso, :log_quorum, :off),
         %{request_origin: :client, provider_override: nil, batch_item?: false} <- ctx.opts,
         true <- LogEvidence.enabled?() and LogEvidence.level(ctx) == "full",
         %{block: {:range, from, to}} when is_integer(from) and is_integer(to) and to - from >= 2 <-
           ctx.prepared_request.log_filter do
      ctx = put_in(ctx.prepared_request.log_blocks, true)

      {%{policy | settle: {:log_quorum, @settings}}, {:start, %{log_range: {from, to}}, [], %{}},
       ctx}
    else
      _unobserved -> nil
    end
  end

  def engage(_ctx, _policy), do: nil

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

  @doc "The facts the Engine compares on an accepted answer: its block digests and operator."
  @spec facts(map(), Channel.t()) :: map()
  def facts(%{decision: {:ok, %Success{log_filter_check: :matched, log_blocks: blocks}}}, channel)
      when is_list(blocks),
      do: %{log_check: {:matched, blocks}, operator: operator(channel)}

  def facts(_attempt, channel), do: %{operator: operator(channel)}

  @doc """
  Starts the peer beside the lane's first send. Its helper takes the next candidate
  `Quorum.eligible?/2` admits that the lane would not demote for this method, through a closed
  circuit, its own send budget and provider capacity, and holds that capacity only for its send.
  It notes the channel it chose as soon as it has one, and reports `{:sent, outcome, walk}` or
  `{:refused, reason}`.
  """
  @spec open(map(), module() | nil) :: map()
  def open(walk, adapter), do: start(&send_peer(walk, adapter, &1, &2))

  defp send_peer(%{channel: lane, rest: rest} = walk, adapter, guard, note) do
    with :ok <- check(UpstreamAdmission.half_free?(), :node_busy),
         :ok <- check(lane.transport == :http, :lane_websocket),
         {:ok, channel, peer_rest} <- pick(rest, walk.ctx, candidate(lane), @peer_tries),
         :ok <- note.(channel),
         peer = %{walk | channel: channel, source: peer_rest, rest: peer_rest, passed_over: []},
         {:ok, peer} <- admit(peer),
         {:ok, peer, deadline} <- reserve(peer),
         {:ok, lease} <- capacity(adapter, peer),
         {:ok, peer} <- activate(peer, deadline, lease) do
      outcome =
        try do
          Shell.run_attempt(%{peer | guard: guard})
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

  # The peer reserves on its own copy of the lane's budget, so the lane's walk keeps its own.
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
  Starts `fun` in a monitored, never-linked helper guarded by the request process. `fun` gets
  the guard and a function that sends `{:chose, ref, channel}` ahead of the result. The helper
  sends `{ref, result}` to an alias of the request process and exits once that process has
  taken the result's bytes. Once `cancel/1` drops the alias, nothing the helper sends can arrive.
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

  # The attempt hands its bytes to the request process; the helper takes them back, so they
  # return if it is stopped before the request process takes them.
  defp deliver(result, owner, to, ref) do
    _ = Capacity.transfer(outcome(result), self())
    monitor = Process.monitor(owner)
    send(to, {ref, result})

    receive do
      {:response_capacity_received, ^ref} -> :ok
      {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
    end
  end

  @doc "Takes a delivered result's bytes and lets the helper exit; bytes that cannot move read as a crash."
  @spec take(map(), term()) :: {:ok, term()} | :lost
  def take(%{pid: pid, monitor: monitor, ref: ref, alias: to}, result) do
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

  @doc "The Engine event for the peer's settled outcome; a failure's bytes are released."
  @spec event(map(), map(), map(), term()) :: tuple()
  def event(observed, %{disposition: :ok}, peer, _outcome),
    do: {:ok, observed.route, facts(peer.attempt, peer.channel)}

  def event(observed, report, peer, outcome) do
    Capacity.release(outcome, :log_quorum_peer_failed)
    {:failure, observed.route, category(peer, report), :terminal, %{}}
  end

  @doc """
  What the runner keeps about the peer once it ends: answered, failed, cut or lost, with its own
  time. A peer stopped before it chose a channel names no provider.
  """
  @spec seen(Channel.t() | nil, term(), non_neg_integer(), map() | nil) :: map()
  def seen(channel, result, us, attempt) do
    %{
      provider: channel && channel.provider_id,
      operator: channel && label(operator(channel)),
      result: result(result),
      us: us,
      bytes: bytes(attempt)
    }
  end

  defp result({:ok, _route, _facts}), do: :answered
  defp result({:failure, _route, category, _, _}), do: {:failed, category}
  defp result(ended) when ended in [:cut, :lost], do: ended

  defp bytes(%{decision: {:ok, %Success{raw_bytes: raw}}}) when is_binary(raw), do: byte_size(raw)
  defp bytes(_attempt), do: 0

  @doc """
  Reports a finished comparison as one `[:lasso, :rpc, :log_quorum]` event and returns the map
  the Outcome keeps as `log_quorum`. It names providers, known vendors and block numbers, never
  hosts, filter contents, addresses or answer rows.
  """
  @spec report(term(), list(), Channel.t() | nil, map() | nil, map(), non_neg_integer()) :: map()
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
    report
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
