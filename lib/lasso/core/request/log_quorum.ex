defmodule Lasso.RPC.LogQuorum do
  @moduledoc """
  The shell's side of the log quorum. A client's numeric range of three or more blocks on a
  `verify_logs: full` chain is also sent to a peer of another operator, and the Engine settles
  the two answers inside the request.

  The request process picks, admits, reserves and pays for the peer beside the lane's first
  send; only the peer's transport runs in a helper. Its outcome is settled as a client attempt.
  `LogEvidence.prove/5` reads the blocks that differ.
  """

  require Logger
  require LassoCore.Ending

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.{UpstreamAdmission, UpstreamResponse}

  alias Lasso.RPC.{
    ChainState,
    Channel,
    LogEvidence,
    PreparedRequest,
    ProviderCapacity,
    RequestContext
  }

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
    on_dispute: LassoCore.LogEvidence.on_dispute()
  }

  # Candidates looked at for a peer before the comparison is refused.
  @peer_tries 16

  @doc """
  The range a request's comparison settles inside the request, or nil: a client's numeric
  `eth_getLogs` range of three or more blocks, not pinned to a provider nor part of a batch, on
  a chain whose profile checks logs in full.
  """
  @spec engaged(map()) :: {non_neg_integer(), non_neg_integer()} | nil
  def engaged(%{method: "eth_getLogs"} = ctx) do
    with %{request_origin: :client, provider_override: nil, batch_item?: false} <- ctx.opts,
         true <- LogEvidence.enabled?() and LogEvidence.level(ctx) == "full",
         {from, to} when to - from >= 2 <- range(ctx) do
      {from, to}
    else
      _narrow -> nil
    end
  end

  def engaged(_ctx), do: nil

  @doc """
  Asks the request's transports for each answer's block digests from the pass that already
  reads its rows, so comparing needs no second read of the bytes.
  """
  @spec digest_on_read(RequestContext.t()) :: RequestContext.t()
  def digest_on_read(%{prepared_request: %PreparedRequest{} = prepared} = ctx),
    do: %{ctx | prepared_request: %{prepared | log_blocks: true}}

  def digest_on_read(ctx), do: ctx

  @doc "The settlement a request's comparison runs under."
  @spec settings() :: Quorum.settings()
  def settings, do: @settings

  defp range(%{prepared_request: %{log_filter: %{block: {:range, from, to}}}})
       when is_integer(from) and is_integer(to),
       do: {from, to}

  defp range(_ctx), do: nil

  # Failures are logged by module only: a crash report would print the walk, and with it the
  # upstream's URL.
  defp run(fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Log quorum peer failed: #{inspect(error.__struct__)}")
      :failed
  catch
    kind, _reason ->
      Logger.warning("Log quorum peer failed: #{kind}")
      :failed
  end

  defp large?(raw),
    do: byte_size(raw) > Application.get_env(:lasso, :log_quorum_max_bytes, 4_194_304)

  # A transport asked for digests computed them in its own pass over the reply; any other
  # answer is read again here.
  defp blocks(%Success{log_filter_check: :matched, log_blocks: blocks}) when is_list(blocks),
    do: blocks

  defp blocks(%Success{log_filter_check: :matched, log_blocks: :unreadable}), do: :unreadable

  defp blocks(%Success{log_filter_check: :matched, raw_bytes: raw}) when is_binary(raw) do
    case UpstreamResponse.parse_unary(raw, nil, true) do
      {:ok, %{log_blocks: blocks}} when is_list(blocks) -> blocks
      _unread -> :unreadable
    end
  end

  defp blocks(_unchecked), do: :unreadable

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:refused, reason}

  @doc """
  Starts a request's own peer beside the lane's candidate. The peer is chosen, admitted,
  reserved in the request's budget one send past the lane's limit, and given provider capacity
  in the request process. Only its transport runs, in a monitored and never-linked helper whose
  attempt stops when the request ends; the helper reports `{ref, outcome}` and keeps its
  answer's bytes until `take_peer/2` takes them. Returns the running peer and the request
  context holding its reservation, or the refusal with the context as it was.
  """
  @spec start_peer(map(), module() | nil) ::
          {:ok, map(), RequestContext.t()} | {:refused, term(), RequestContext.t()}
  def start_peer(%{channel: lane, rest: rest, ctx: ctx} = walk, adapter) do
    {_from, to} = range(ctx)
    ready = &ready(walk, adapter, &1, &2)

    with :ok <- check(UpstreamAdmission.half_free?(), :node_busy),
         {:ok, peer, lease} <-
           next_peer(rest, {ctx, candidate(lane), to, ready}, @peer_tries, :no_peer, nil) do
      {:ok, spawn_peer(peer, lease), %{ctx | request: peer.ctx.request}}
    else
      {:refused, reason} -> {:refused, reason, ctx}
    end
  end

  # A candidate becomes the peer once it is admitted for the request's params through a closed
  # circuit, holds a send reservation and provider capacity, and has paid for its send from the
  # provider's budget; otherwise the next one is tried. A peer refused here leaves its provider
  # to the lane.
  defp ready(walk, adapter, channel, rest) do
    peer = %{walk | channel: channel, source: rest, rest: rest, passed_over: []}

    with {:ok, peer} <- admit(peer),
         {:ok, peer, deadline} <- reserved(reserve_peer(peer), peer),
         {:ok, lease} <- reserved(peer_capacity(adapter, peer), peer),
         :ok <- reserved(pay(channel, lease), peer),
         {:ok, peer} <- activate(peer, deadline, lease) do
      {:ok, peer, lease}
    end
  end

  defp reserved({:refused, _reason} = refused, peer) do
    Shell.effect(:abandon_receipt, peer)
    refused
  end

  defp reserved(reserved, _peer), do: reserved

  defp reserve_peer(%{ctx: %{request: %{budget: budget} = request} = ctx} = peer) do
    with {:ok, {instance, transport}, now, fallback} <- Shell.reservation(peer),
         {:ok, budget} <- Budget.admit_candidate(budget, now),
         {:ok, budget, timeout} <-
           Budget.reserve_peer_dispatch(budget, instance, transport, now, fallback) do
      ctx = %{ctx | request: %{request | budget: budget}}
      {:ok, %{peer | ctx: ctx}, Budget.attempt_deadline_us(budget, now, timeout)}
    else
      _refused -> {:refused, :peer_budget}
    end
  end

  defp peer_capacity(adapter, peer) do
    case Shell.dispatch_capacity(adapter, peer) do
      {:ok, lease} -> {:ok, lease}
      _denied -> {:refused, :provider_capacity}
    end
  end

  # The peer's send spends from its provider's budget only while half the burst stays for
  # ordinary requests.
  defp pay(channel, lease) do
    with {:error, _exhausted} <- UpstreamAdmission.admit_budget(bucket(channel), :http, :half) do
      ProviderCapacity.release(lease)
      {:refused, :peer_budget}
    end
  end

  defp spawn_peer(%{ctx: ctx} = peer, lease) do
    peer = %{peer | ctx: put_in(ctx.prepared_request.budget_paid, true)}
    head = sent_head(ctx.chain_id, peer.channel)
    owner = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.set_label({__MODULE__, :peer})

        run(fn ->
          guard = ExecutionScope.open(ExecutionScope.monitored(self(), owner))
          event = %{chain_id: ctx.chain_id}
          :telemetry.execute([:lasso, :rpc, :log_quorum, :send], %{count: 1}, event)
          outcome = Shell.run_attempt(%{peer | guard: guard})
          # Its own again, but as an answer kept, so its send no longer counts as in flight.
          _kept = Capacity.transfer(outcome, self())
          Capacity.deliver(outcome, owner, ref, {ref, outcome})
        end)
      end)

    %{pid: pid, monitor: monitor, ref: ref, walk: peer, lease: lease, sent_head: head}
  end

  @doc """
  Takes the bytes of a reported answer from the peer's helper and lets the helper go. The bytes
  of a helper that ended after its report are already released, so its answer is not used. A
  transfer that timed out may still happen, so a failed one is followed by a release.
  """
  @spec take_peer(map(), map()) :: :ok | {:error, term()}
  def take_peer(outcome, %{pid: pid, ref: ref}) do
    taken = Capacity.transfer(outcome, self())
    if taken != :ok, do: Capacity.release(outcome, :handoff_failed)
    send(pid, {:response_capacity_received, ref})
    taken
  end

  @doc """
  Settles a peer's outcome in the request process as a client attempt: its breaker,
  projections, provider knowledge and the request's ledger hear it as they would any attempt.
  """
  @spec settle_peer(map(), map(), RequestContext.t()) :: {map(), map(), map()}
  def settle_peer(outcome, %{walk: walk, lease: lease}, ctx) do
    ProviderCapacity.release(lease)
    lane = Map.take(ctx, [:selected_provider, :circuit_breaker_state, :last_attempt_error])
    peer = Map.take(walk.ctx, [:selected_provider, :circuit_breaker_state])
    {observed, report, walk} = Shell.settle_attempt(outcome, %{walk | ctx: Map.merge(ctx, peer)})

    credential =
      if match?(Ending.response(kind: :success), observed.ending),
        do: :credential_answered,
        else: :no_credential_answer

    walk = Shell.effect({:commit_attempt, credential}, walk)
    {observed, report, %{walk | ctx: Map.merge(walk.ctx, lane)}}
  end

  @doc """
  Stops a peer not settled: an answer it already reported is let go, its helper is ended, and
  its provider capacity is released. Bytes it had not reported go with the helper. A lost
  send is a cancelled loser, so nothing reports it to the breaker.
  """
  @spec stop_peer(map()) :: :ok
  def stop_peer(%{pid: pid, monitor: monitor, ref: ref, lease: lease}) do
    _released = drop_report(ref)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    end

    _released = drop_report(ref)
    ProviderCapacity.release(lease)
  end

  defp drop_report(ref) do
    receive do
      {^ref, outcome} -> Capacity.release(outcome, :log_quorum_cut)
    after
      0 -> :ok
    end
  end

  @doc "Releases the provider capacity of a peer whose helper ended before its answer was taken."
  @spec lose_peer(map()) :: :ok
  def lose_peer(%{lease: lease}), do: ProviderCapacity.release(lease)

  @doc """
  The answering instance's tracked head and that observation's time, taken as its attempt is
  sent and only while the observation is fresh then, or `nil`.
  """
  @spec sent_head(pos_integer(), Channel.t() | nil) :: {integer(), integer()} | nil
  def sent_head(chain_id, %Channel{instance_id: instance}) when is_binary(instance) do
    case ChainState.fresh_provider_height(chain_id, instance) do
      {:ok, height, at} -> {height, at}
      _stale_or_unknown -> nil
    end
  end

  def sent_head(_chain_id, _channel), do: nil

  @doc """
  What the Engine settles an accepted answer on: the block digests of an answer that matched
  its filter, from the transport's read or read again from its bytes, its operator and the head
  its instance was tracked at when the attempt was sent. Only the HTTP transport supplies
  digests, so a WebSocket answer is read again here, in the request's process. An answer
  without transport digests and over `:lasso, :log_quorum_max_bytes` is not read and is
  `:too_large`.
  """
  @spec facts(map(), {integer(), integer()} | nil) :: map()
  def facts(%{decision: {:ok, %Success{} = success}, channel: %Channel{} = channel}, sent_head) do
    check =
      cond do
        success.log_blocks != nil -> {:matched, blocks(success)}
        not is_binary(success.raw_bytes) -> :unchecked
        large?(success.raw_bytes) -> :too_large
        true -> {:matched, blocks(success)}
      end

    head = with {height, _at} <- sent_head, do: height
    facts = %{operator: SiblingLast.operator(channel), head: head}
    if check == {:matched, :unreadable}, do: facts, else: Map.put(facts, :log_check, check)
  end

  def facts(_attempt, _sent_head), do: %{}

  @doc "The error a request returns when two operators' answers differ and no proof settles it."
  @spec dispute_error() :: Lasso.JSONRPC.Error.t()
  def dispute_error,
    do:
      Lasso.JSONRPC.Error.new(-32_000, "Upstreams disagree about these logs, retry",
        data: %{reason: :sources_disagree},
        category: :provider_error,
        retriable?: true,
        breaker_penalty?: false
      )

  @doc """
  The Outcome's account of a request's comparison: its status, why it was not compared, from
  which block a behind side's tail went uncompared, the peer, and how many differing blocks
  the proof decided.
  """
  @spec outcome(term(), map(), map()) :: map()
  def outcome(verdict, engine_quorum, %{peer: peer}) do
    differences = Quorum.report(engine_quorum)

    proven =
      Enum.count(differences, fn {_n, _kind, sides} ->
        Enum.any?(Tuple.to_list(sides), &(&1 in [:matched, :contradicted]))
      end)

    {status, reason, from} = status(verdict)

    %{
      status: status,
      reason: reason,
      not_compared_from: from,
      peer: peer_provider(peer),
      differing_blocks: if(differences != [], do: length(differences)),
      proven_blocks: if(differences != [], do: proven)
    }
  end

  @doc """
  Counts one acted-on comparison as `[:lasso, :rpc, :log_quorum, :outcome]`, labelled with the
  chain, the outcome's `status` and its `reason`. It names no provider, host or filter.
  """
  @spec report_outcome(pos_integer(), map()) :: :ok
  def report_outcome(chain_id, %{status: status, reason: reason}) do
    :telemetry.execute([:lasso, :rpc, :log_quorum, :outcome], %{count: 1}, %{
      chain_id: chain_id,
      outcome: status,
      reason: reason
    })
  end

  defp status(:agreed), do: {:compared, nil, nil}
  defp status(:settled), do: {:settled, nil, nil}
  defp status({:settled, reason}), do: {:settled, reason, nil}
  defp status(:other_disproven), do: {:other_disproven, nil, nil}
  defp status({:other_disproven, from}), do: {:other_disproven, nil, from}
  defp status({:other_disproven, from, reason}), do: {:other_disproven, reason, from}
  defp status({:unavailable, {:behind, from}}), do: {:not_compared, :behind, from}
  defp status({:unavailable, {:peer_refused, reason}}), do: {:not_compared, flat(reason), nil}
  defp status({:unavailable, reason}), do: {:not_compared, flat(reason), nil}
  defp status({:disputed, reason}), do: {:disputed, reason, nil}
  defp status(_none), do: {:not_compared, :no_answer, nil}

  defp flat(reason) when is_atom(reason), do: reason
  defp flat({:route, {:attempt_refused, reason}}), do: reason
  defp flat({_scope, reason}) when is_atom(reason), do: reason
  defp flat(_reason), do: :peer_refused

  defp peer_provider({:running, _id, %{walk: %{channel: channel}}}), do: channel.provider_id
  defp peer_provider({_tag, _id, %Channel{} = channel}), do: channel.provider_id
  defp peer_provider(_peer), do: nil

  defp candidate(channel),
    do: %{
      provider: channel.provider_id,
      operator: SiblingLast.operator(channel),
      transport: channel.transport,
      budget: budget(channel)
    }

  # A comparison may spend one of a declared budget's calls when that leaves at least half its
  # burst for ordinary requests; this reading picks the candidate, and the debit itself enforces
  # the floor.
  defp budget(%Channel{template_provider_config: config} = channel) when is_map(config) do
    bucket = bucket(channel)

    cond do
      is_nil(Map.get(config, :request_budget, config["request_budget"])) -> :none
      bucket != nil and UpstreamAdmission.budget_room?(bucket) -> :none
      true -> :declared
    end
  end

  defp budget(_channel), do: :none

  defp bucket(%Channel{raw_channel: %{request_config: %{request_budget_handle: bucket}}}),
    do: bucket

  defp bucket(_channel), do: nil

  # A candidate whose tracked head is below the range's end is taken only when no other is ready,
  # and one that cannot take the request is passed over for the next.
  defp next_peer(
         %CandidateCursor{} = cursor,
         {ctx, lane, to, ready} = wanted,
         tries,
         refusal,
         behind
       )
       when tries > 0 do
    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, rest} ->
        cond do
          not Quorum.eligible?(lane, candidate(channel)) or
              Shell.learned_method_refused?(ctx, channel) ->
            next_peer(rest, wanted, tries - 1, refusal, behind)

          behind?(ctx.chain_id, channel, to) ->
            next_peer(rest, wanted, tries - 1, :behind, behind || {channel, rest})

          true ->
            case ready.(channel, rest) do
              {:refused, reason} -> next_peer(rest, wanted, tries - 1, reason, behind)
              taken -> taken
            end
        end

      _done_or_stale ->
        passed(refusal, behind, ready)
    end
  end

  defp next_peer(_source, {_ctx, _lane, _to, ready}, _tries, refusal, behind),
    do: passed(refusal, behind, ready)

  defp passed(_refusal, {channel, rest}, ready), do: ready.(channel, rest)
  defp passed(refusal, nil, _ready), do: {:refused, refusal}

  defp behind?(chain_id, %Channel{instance_id: instance}, to) when is_binary(instance) do
    case ChainState.provider_height(chain_id, instance) do
      {:ok, height, _at} -> height < to
      _unknown -> false
    end
  end

  defp behind?(_chain_id, _channel, _to), do: false

  defp admit(peer) do
    case Shell.admit_peer(peer) do
      {:ok, peer} -> {:ok, peer}
      {:error, _reason} -> {:refused, :peer_circuit}
      {:rejected, _kind} -> {:refused, :peer_params}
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
end
