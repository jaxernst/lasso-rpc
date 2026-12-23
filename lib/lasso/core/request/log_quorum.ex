defmodule Lasso.RPC.LogQuorum do
  @moduledoc """
  The shell's side of `settle: {:log_quorum, settings}`, for observation only. With
  `:lasso, :log_quorum` set to `:observe`, a client's numeric range of three or more blocks on a
  `verify_logs: full` chain also goes to a peer of another operator, and the caller is still
  served the lane's answer. The peer runs in a monitored, never-linked helper that hands its
  bytes to the request process, where every effect of its outcome runs.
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
  Opens the peer beside the lane's first send: the next candidate `Quorum.eligible?/2` admits,
  through a closed circuit, the send budget and provider capacity. The lane then skips its
  provider. A refusal leaves the context as it was.
  """
  @spec open(map(), module() | nil) ::
          {:ok, map(), map()} | {:refused, atom()}
  def open(%{channel: lane, rest: rest} = walk, adapter) do
    with :ok <- check(UpstreamAdmission.half_free?(), :node_busy),
         :ok <- check(lane.transport == :http, :lane_websocket),
         {:ok, channel, peer_rest} <- pick(rest, candidate(lane), @peer_tries),
         peer = %{walk | channel: channel, source: peer_rest, rest: peer_rest, passed_over: []},
         {:ok, peer} <- admit(peer),
         {:ok, peer, deadline} <- reserve(peer),
         {:ok, lease} <- capacity(adapter, peer),
         {:ok, peer} <- activate(peer, deadline, lease) do
      helper = start(fn guard -> attempt(%{peer | guard: guard}) end)
      lane_walk = %{exclude(walk, channel) | ctx: %{walk.ctx | request: peer.ctx.request}}
      {:ok, %{helper: helper, walk: peer, lease: lease}, lane_walk}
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

  defp pick(%CandidateCursor{} = cursor, lane, tries) when tries > 0 do
    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, rest} ->
        if Quorum.eligible?(lane, candidate(channel)),
          do: {:ok, channel, rest},
          else: pick(rest, lane, tries - 1)

      _done_or_stale ->
        {:refused, :no_peer}
    end
  end

  defp pick(_source, _lane, _tries), do: {:refused, :no_peer}

  defp admit(peer) do
    case Shell.admit_peer(peer) do
      {:ok, peer} -> {:ok, peer}
      {:error, _reason} -> {:refused, :peer_circuit}
      {:rejected, _kind} -> {:refused, :peer_params}
    end
  end

  # The peer's candidate and send are one more than the lane's allowance, so the lane's
  # failover keeps its depth.
  defp reserve(%{ctx: %{request: %{budget: budget} = request} = ctx} = peer) do
    budget = %{
      budget
      | dispatch_limit: budget.dispatch_limit + 1,
        candidate_admission_limit: budget.candidate_admission_limit + 1
    }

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

  # Runs in the helper. A cancelled attempt lets go of its own bytes rather than deliver them.
  defp attempt(peer) do
    outcome = Shell.run_attempt(peer)

    if RequestOwner.shutdown_requested?() do
      Capacity.release(outcome, :log_quorum_cancelled)
      exit(:shutdown)
    end

    outcome
  end

  defp exclude(%{source: source, rest: rest} = walk, %Channel{provider_id: provider}),
    do: %{
      walk
      | source: exclude_provider(source, provider),
        rest: exclude_provider(rest, provider)
    }

  defp exclude_provider(%CandidateCursor{} = cursor, provider),
    do: CandidateCursor.exclude_provider(cursor, provider)

  defp exclude_provider(source, _provider), do: source

  @doc """
  Starts `fun` in a monitored, never-linked helper guarded by the request process. It sends
  `{ref, result}` and exits once the request process has taken the result's bytes.
  """
  @spec start((ExecutionScope.CallerGuard.t() -> term())) :: map()
  def start(fun) do
    owner = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        guard = ExecutionScope.open(ExecutionScope.monitored(self(), owner))
        result = fun.(guard)
        Capacity.deliver(result, owner, ref, {ref, result})
      end)

    %{pid: pid, monitor: monitor, ref: ref}
  end

  @doc "Takes a delivered result's bytes and lets the helper exit; bytes that cannot move read as a crash."
  @spec take(map(), term()) :: {:ok, term()} | :lost
  def take(%{pid: pid, monitor: monitor, ref: ref}, result) do
    taken =
      case Capacity.transfer(result, self()) do
        :ok ->
          {:ok, result}

        {:error, _reason} ->
          Capacity.release(result, :handoff_failed)
          :lost
      end

    send(pid, {:response_capacity_received, ref})
    Process.demonitor(monitor, [:flush])
    taken
  end

  @doc "Stops a helper and drops a result it sent; bytes it still holds return when it exits."
  @spec cancel(map()) :: :ok
  def cancel(%{pid: pid, monitor: monitor, ref: ref}) do
    Process.exit(pid, :shutdown)
    Process.demonitor(monitor, [:flush])

    receive do
      {^ref, _result} -> :ok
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

  @doc "What the runner keeps about the peer's send once it ends: answered, failed, cut or lost."
  @spec seen(map(), term(), map() | nil) :: map()
  def seen(%{walk: %{channel: channel}, sent_at: sent_at}, result, attempt) do
    %{
      provider: channel.provider_id,
      operator: label(operator(channel)),
      result: result(result),
      us: System.monotonic_time(:microsecond) - sent_at,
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
  the Outcome keeps as `log_quorum`. It names providers, operators and block numbers, never
  filter contents, addresses or answer rows.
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

  defp label({:vendor, vendor}), do: to_string(vendor)
  defp label({:host, host}), do: host
  defp label({:host, host, port}), do: "#{host}:#{port}"
  defp label(nil), do: nil

  defp category(peer, report) do
    case Shell.translate_failure(peer, false, report.details) do
      {:ok, :upstream, %{data: %{max_block_range: _}}} -> :log_range_limit
      {_kind, %{category: category}} -> category
      {:ok, _source, %{category: category}} -> category
      _other -> :upstream_failure
    end
  end
end
