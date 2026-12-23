defmodule Lasso.RPC.HeadPolicy do
  @moduledoc """
  Opt-in block continuity for choosing a recent block.

  Local choices verify a provider block and atomically advance an instance floor.
  A fresh qualified reference caps advances unless another upstream's fresh
  observation supports the answered height.
  Only the upstream that established a floor may revise its hash at equal height.
  Global choices use BlockPublication admission and a durable fleet publication.
  Explicit block reads retain their selectors. Provider observations do not prove
  canonicality or state availability.
  """

  alias Lasso.BlockPublication.Admission
  alias Lasso.BlockSync.Registry
  alias Lasso.Config.ConfigStore
  alias Lasso.JSONRPC.{Error, Quantity}
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.HeadEvidence
  alias Lasso.RPC.{HeadRecovery, PreparedRequest, RequestContext}
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.HeadSuitability
  alias LassoCore.Head

  @table :lasso_accepted_heads

  @spec create_table!() :: :ok
  def create_table! do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.insert(
      @table,
      {:generation, Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}
    )

    :ok
  end

  @spec valid_mode?(term()) :: boolean()
  def valid_mode?(mode), do: mode in ["off", "local", "global"]

  @spec initialize(RequestContext.t()) :: RequestContext.t()
  def initialize(ctx) do
    case Head.protected(ctx.opts.request_origin, ctx.method, ctx.params) do
      {:some, _acquisition} -> initialized(configured(ctx), ctx)
      :none -> ctx
    end
  end

  defp configured(ctx) do
    case ConfigStore.get_chain(ctx.opts.profile, ctx.chain_id) do
      {:ok, %{head_policy: "local"} = chain} -> {:local, chain}
      {:ok, %{head_policy: "global"} = chain} -> {:global, chain}
      _ -> :off
    end
  end

  defp initialized(:off, ctx), do: ctx

  defp initialized({mode, chain}, ctx) do
    key = {ctx.opts.profile, ctx.chain_id}
    floor = if mode == :local, do: snapshot_floor(key)
    recovery = if mode == :local, do: HeadRecovery.read(key)
    block_time = Head.block_time(chain.block_time_ms)

    %{
      ctx
      | head_policy: %{
          key: key,
          mode: Atom.to_string(mode),
          floor: floor,
          generation: generation(),
          recovery: recovery,
          max_head_age_ms: Head.max_age_ms(block_time),
          target: nil,
          minimum_height: if(is_map(floor), do: floor.height),
          comparison: HeadEvidence.policy(ctx.chain_id, chain.block_time_ms),
          reference: nil,
          reference_height: nil,
          last_error: nil,
          evidence: nil
        }
    }
  end

  @spec selection_request(RequestContext.t()) :: {String.t(), list() | map()}
  def selection_request(%{head_policy: nil} = ctx), do: {ctx.method, ctx.params}

  def selection_request(%{head_policy: %{mode: "global"}} = ctx),
    do: Admission.selection_request(ctx)

  def selection_request(ctx), do: {"eth_getBlockByNumber", ["latest", full?(ctx)]}

  @doc "A recovered height affects preference, never local admission."
  @spec selection_options(RequestContext.t()) :: keyword()
  def selection_options(%{head_policy: %{mode: "local"} = policy}) do
    case Head.preferred_height(recovered(policy.recovery), option(policy.minimum_height)) do
      {:some, height} -> [preferred_head_height: height]
      :none -> []
    end
  end

  def selection_options(_ctx), do: []

  @spec prepare_attempt(RequestContext.t()) :: RequestContext.t()
  def prepare_attempt(%{head_policy: nil} = ctx), do: ctx

  def prepare_attempt(%{head_policy: %{mode: "global"}} = ctx),
    do: Admission.prepare_attempt(ctx)

  def prepare_attempt(ctx) do
    policy = ctx.head_policy
    reference = qualified_reference(ctx.opts.profile, ctx.chain_id)
    attempt = if is_nil(policy.last_error), do: :first, else: :retry

    target =
      attempt |> Head.target(System.system_time(:millisecond), floor_bounds(policy)) |> value()

    request = %{
      ctx.rpc_request
      | "method" => "eth_getBlockByNumber",
        "params" => [
          if(is_integer(target), do: Quantity.encode(target), else: "latest"),
          full?(ctx)
        ]
    }

    {:ok, prepared} = PreparedRequest.new(request, ctx.prepared_request.transport_id)

    %{
      ctx
      | prepared_request: prepared,
        head_policy: %{
          policy
          | target: target,
            reference: reference,
            reference_height: reference && reference.reference_height
        }
    }
  end

  @spec accept(Success.t(), RequestContext.t(), String.t()) ::
          {:ok, Success.t(), RequestContext.t()}
          | {:retry, Error.t(), RequestContext.t()}
          | {:error, Error.t(), RequestContext.t()}
  def accept(result, ctx, source) do
    case admit(result, ctx, source) do
      {:ok, _result, _ctx} = accepted ->
        accepted

      {_refusal, error, ctx} = refused ->
        :ok = Admission.record_refusal(ctx, error)
        refused
    end
  end

  defp admit(result, ctx, source) do
    case Head.accept(mode(ctx.head_policy), Admission.guarded?(ctx)) do
      :check_published -> Admission.accept(result, ctx)
      {:refuse, reason} -> {:error, Admission.error(reason), ctx}
      :pass -> {:ok, result, ctx}
      :check_header -> check_header(result, ctx, source)
    end
  end

  defp mode(nil), do: :off
  defp mode(%{mode: "global"}), do: :global
  defp mode(_policy), do: :local

  defp check_header(result, %{head_policy: policy} = ctx, source) do
    now = System.system_time(:millisecond)
    header = header(result)
    bounds = {option(policy.target), floor_bounds(policy), policy.max_head_age_ms}

    with action when action in [:advance, :reseat] <- Head.header(now, header, bounds),
         {:ok, height, timestamp, decoded} = header,
         :ok <- validate_reference(policy, height, now, source),
         :ok <- install(action, policy, height, decoded["hash"], source, timestamp * 1_000, now) do
      accepted(now, header, result, ctx)
    else
      {:reject, reason} -> reject(ctx, reason)
      {:error, :head_above_reference, evidence} -> reject(ctx, :head_above_reference, evidence)
      {:error, reason} -> reject(ctx, reason)
    end
  end

  defp header(%Success{} = response) do
    with {:ok, %{"number" => number, "timestamp" => timestamp, "hash" => hash} = header} <-
           Success.decode_result(response),
         {:ok, height} <- Quantity.decode(number),
         {:ok, timestamp} <- Quantity.decode(timestamp),
         true <- valid_hash?(hash) do
      {:ok, height, timestamp, header}
    else
      _ -> :invalid
    end
  end

  defp accepted(now, {:ok, height, timestamp, header}, response, ctx) do
    policy = ctx.head_policy
    number = header["number"]

    evidence = %{
      policy: "local",
      scope: "profile_chain_instance",
      instance: Lasso.Cluster.Topology.self_node_id(),
      generation: generation(),
      block_number: number,
      block_hash: header["hash"],
      block_age_ms: Head.age_ms(now, timestamp),
      max_head_age_ms: policy.max_head_age_ms,
      reference_height: policy.reference_height,
      minimum_height: policy.minimum_height,
      recovery_height: policy.recovery && policy.recovery.height,
      recovery_gap_blocks: policy.recovery |> recovered() |> Head.recovery_gap(height) |> value(),
      upstream_method: "eth_getBlockByNumber"
    }

    result =
      if ctx.method == "eth_blockNumber" do
        %{
          response
          | raw_bytes:
              Jason.encode!(%{
                "jsonrpc" => response.jsonrpc,
                "id" => response.id,
                "result" => number
              })
        }
      else
        response
      end

    {:ok, result, %{ctx | head_policy: %{policy | evidence: evidence, last_error: nil}}}
  end

  @doc "Answers a block number from the accepted head when `LassoCore.Head.hold/4` allows it."
  @spec hold(RequestContext.t()) ::
          {:continue, RequestContext.t()} | {:ok, Success.t(), RequestContext.t()}
  def hold(
        %{
          method: "eth_blockNumber",
          opts: %{provider_override: nil, captured_channel: nil},
          head_policy: %{mode: "local", floor: %{height: height, hash: hash, epoch: epoch}}
        } = ctx
      )
      when is_integer(height) do
    now = System.system_time(:millisecond)
    reference = qualified_reference(ctx.opts.profile, ctx.chain_id)
    head = {height, epoch[:block_timestamp_ms], epoch[:slot_run]}
    voters = voters(ctx.chain_id, reference, head, hash)

    case Head.hold(now, head, voters, reference_height(reference, now)) do
      {:some, age} ->
        number = Quantity.encode(height)
        id = ctx.rpc_request["id"]
        bytes = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => number})

        evidence = %{
          policy: "local",
          scope: "profile_chain_instance",
          source: "lasso_head",
          instance: Lasso.Cluster.Topology.self_node_id(),
          block_number: number,
          block_hash: hash,
          block_age_ms: age,
          voters: voters
        }

        policy = %{ctx.head_policy | evidence: evidence}
        {:ok, %Success{id: id, jsonrpc: "2.0", raw_bytes: bytes}, %{ctx | head_policy: policy}}

      :none ->
        {:continue, ctx}
    end
  end

  def hold(ctx), do: {:continue, ctx}

  defp voters(chain_id, reference, {height, timestamp_ms, _run}, hash) do
    length(
      for instance <- (reference && reference.supporting_instances) || [],
          transport <- [:http, :ws],
          {:ok, %{height: ^height, block_hash: seen, block_timestamp: seconds} = observation} <-
            [Registry.get_observation(chain_id, instance, transport)],
          is_binary(seen) and is_integer(seconds) and seconds * 1_000 == timestamp_ms and
            String.downcase(seen) == hash,
          uniq: true,
          do: Map.get(observation.attributes, :head_voter_identity, instance)
    )
  end

  defp reference_height(%HeadSnapshot{reference_height: height, valid_through_ms: through}, now)
       when is_integer(height) and now <= through,
       do: {:some, height}

  defp reference_height(_reference, _now), do: :none

  @spec metadata(RequestContext.t()) :: map() | nil
  def metadata(%{head_policy: %{evidence: evidence}}), do: evidence
  def metadata(_), do: nil

  defp reject(ctx, reason, evidence \\ %{}) do
    policy = ctx.head_policy

    error =
      Error.new(-32_001, "Head policy could not establish an eligible block",
        category: :block_not_available,
        retriable?: true,
        breaker_penalty?: false,
        data:
          Map.merge(
            %{
              policy: "local",
              scope: "profile_chain_instance",
              reason: reason_text(reason),
              minimum_height: policy.minimum_height,
              target_height: policy.target,
              max_head_age_ms: policy.max_head_age_ms
            },
            evidence
          )
      )

    {:retry, error, %{ctx | head_policy: %{policy | last_error: error}}}
  end

  defp valid_hash?(hash) when is_binary(hash), do: Regex.match?(~r/\A0x[0-9a-fA-F]{64}\z/, hash)
  defp valid_hash?(_), do: false

  defp full?(ctx) do
    {:some, acquisition} = Head.acquisition(ctx.method, ctx.params)
    Head.full?(acquisition)
  end

  defp recovered(%{height: height}), do: {:some, height}
  defp recovered(nil), do: :none

  defp option(nil), do: :none
  defp option(value), do: {:some, value}

  defp value({:some, value}), do: value
  defp value(:none), do: nil

  defp floor_bounds(policy) do
    {policy.floor, policy.comparison.block_time_ms, policy.comparison.agreement_window_ms}
  end

  defp install(_action, %{floor: :unavailable}, _height, _hash, _source, _timestamp, _now),
    do: {:error, :floor_unavailable}

  defp install(action, policy, height, hash, source, timestamp, now) do
    if generation() == policy.generation do
      hash = String.downcase(hash)

      epoch = %{
        source: source,
        revision: make_ref(),
        block_timestamp_ms: timestamp,
        installed_at_ms: now,
        slot_run: Head.slot_run(previous(policy.floor), height, timestamp, now)
      }

      case action do
        :advance -> advance(policy, height, hash, epoch)
        :reseat -> reseat(policy, height, hash, epoch)
      end
    else
      {:error, :floor_unavailable}
    end
  rescue
    ArgumentError -> {:error, :floor_unavailable}
  end

  defp previous(%{height: height, epoch: epoch}),
    do: {height, epoch[:block_timestamp_ms], epoch[:slot_run] || {0, 0, 0}}

  defp reseat(%{key: key, floor: floor}, height, hash, epoch) do
    old = {key, floor.height, floor.hash, floor.epoch}
    # A new fence prevents requests from the old floor from restoring it in flight.
    replacement = {key, height, hash, Map.put(epoch, :fence, make_ref())}

    case :ets.select_replace(@table, [{old, [], [{:const, replacement}]}]) do
      1 -> :ok
      0 -> {:error, :head_regression}
    end
  end

  defp advance(policy, height, hash, next_epoch) do
    key = policy.key
    epoch = policy.floor.epoch
    fence = epoch.fence
    source = next_epoch.source
    replacement = {:const, {key, height, hash, Map.put(next_epoch, :fence, fence)}}

    # Only the floor's source may revise its hash, against the exact snapshot.
    revision =
      case policy.floor do
        %{height: ^height, hash: previous, epoch: %{source: ^source}}
        when is_binary(source) and previous != hash ->
          [{{key, height, previous, epoch}, [], [replacement]}]

        _ ->
          []
      end

    :ets.select_replace(
      @table,
      [
        {{key, nil, :_, %{fence: fence}}, [], [replacement]},
        {{key, :"$1", :_, %{fence: fence}}, [{:is_integer, :"$1"}, {:<, :"$1", height}],
         [replacement]}
      ] ++ revision
    )

    case :ets.lookup(@table, key) do
      [{^key, floor, _, %{fence: ^fence}}] when is_integer(floor) and height < floor -> :ok
      [{^key, ^height, ^hash, %{fence: ^fence}}] -> :ok
      [{^key, ^height, _, %{fence: ^fence}}] -> {:error, :block_hash_changed}
      _unavailable -> {:error, :floor_unavailable}
    end
  end

  defp snapshot_floor(key) do
    :ets.insert_new(@table, {key, nil, nil, fresh_epoch()})

    case :ets.lookup(@table, key) do
      [{^key, :fenced, _, _}] -> :unavailable
      [{^key, height, hash, epoch}] -> %{height: height, hash: hash, epoch: epoch}
      [] -> :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Atomically closes the local floor and returns its last accepted height."
  @spec fence_local({String.t(), pos_integer()}) :: non_neg_integer() | nil
  def fence_local(key) do
    case :ets.lookup(@table, key) do
      [{^key, :fenced, {height, _hash}, _}] ->
        height

      [{^key, height, hash, epoch} = old] ->
        fenced = {key, :fenced, {height, hash}, Map.merge(epoch, fresh_epoch())}

        case :ets.select_replace(@table, [
               {old, [], [{:const, fenced}]}
             ]) do
          1 -> height
          0 -> fence_local(key)
        end

      [] ->
        if :ets.insert_new(@table, {key, :fenced, {nil, nil}, fresh_epoch()}),
          do: nil,
          else: fence_local(key)
    end
  end

  @doc "Restores local policy admission after the fleet finishes disabling."
  @spec release_local({String.t(), pos_integer()}, map() | nil) :: :ok | true | non_neg_integer()
  def release_local(key, published) do
    case :ets.lookup(@table, key) do
      [{^key, :fenced, remembered, epoch} = old] ->
        replacement =
          restored_floor(key, remembered, epoch, published, System.system_time(:millisecond))

        :ets.select_replace(@table, [{old, [], [{:const, replacement}]}])

      _ ->
        :ok
    end
  end

  defp restored_floor(
         key,
         {height, _hash},
         epoch,
         %{"height" => published, "hash" => hash} = block,
         now
       )
       when is_nil(height) or published > height do
    epoch = Map.merge(epoch, %{block_timestamp_ms: block["timestamp_ms"], installed_at_ms: now})

    {key, published, String.downcase(hash), epoch}
  end

  defp restored_floor(key, {height, hash}, epoch, _publication, _now),
    do: {key, height, hash, epoch}

  defp fresh_epoch, do: %{fence: make_ref(), source: nil, revision: make_ref(), slot_run: nil}

  defp generation do
    :ets.lookup_element(@table, :generation, 2)
  end

  defp validate_reference(%{reference: nil}, _height, _now, _source), do: :ok

  defp validate_reference(policy, height, now, source) do
    case HeadSuitability.reference_refusal(
           policy.reference,
           policy.comparison,
           height,
           now,
           source
         ) do
      nil -> :ok
      evidence -> {:error, :head_above_reference, evidence}
    end
  end

  defp reason_text(:head_above_reference), do: "head_above_reference"
  defp reason_text(reason), do: Head.reason_text(reason)

  defp qualified_reference(profile, chain_id) do
    case HeadEvidence.snapshot(profile, chain_id) do
      {:ok, %HeadSnapshot{qualification: :qualified} = snapshot} -> snapshot
      _unavailable -> nil
    end
  end
end
