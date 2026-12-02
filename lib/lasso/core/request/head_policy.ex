defmodule Lasso.RPC.HeadPolicy do
  @moduledoc """
  Opt-in block continuity for choosing a recent block.

  Local choices verify a provider block and atomically advance an instance floor.
  Only the upstream that established a floor may revise its hash at equal height.
  Global choices use BlockPublication admission and a durable fleet publication.
  Explicit block reads retain their selectors. Provider observations do not prove
  canonicality or state availability.
  """

  alias Lasso.BlockPublication.Admission
  alias Lasso.Config.ConfigStore
  alias Lasso.JSONRPC.{Error, Quantity}
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.HeadEvidence
  alias Lasso.RPC.{Facts, HeadRecovery, PreparedRequest, RequestContext}
  alias Lasso.RPC.Response.Success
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

  @spec acquisition?(String.t(), term()) :: boolean()
  def acquisition?(method, params), do: Head.acquisition?(method, params)

  @spec initialize(RequestContext.t()) :: RequestContext.t()
  def initialize(ctx) do
    protected = Head.protected(ctx.opts.request_origin, ctx.method, ctx.params)
    {mode, facts} = Facts.collect(&Head.policy(protected, &1), &configured(&1, &2, ctx))
    initialized(mode, facts, ctx)
  end

  defp configured(:configured, _facts, ctx) do
    case ConfigStore.get_chain(ctx.opts.profile, ctx.chain_id) do
      {:ok, %{head_policy: "local"} = chain} -> {:local, chain}
      {:ok, %{head_policy: "global"} = chain} -> {:global, chain}
      _ -> :off
    end
  end

  defp initialized(:off, _facts, ctx), do: ctx

  defp initialized(mode, %{configured: {mode, chain}}, ctx) do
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
    reference = reference_height(ctx.opts.profile, ctx.chain_id)
    attempt = if is_nil(policy.last_error), do: :first, else: :retry
    target = attempt |> Head.target(option(policy.minimum_height)) |> value()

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
            reference_height: reference
        }
    }
  end

  @spec accept(Success.t(), RequestContext.t(), String.t()) ::
          {:ok, Success.t(), RequestContext.t()}
          | {:retry, Error.t(), RequestContext.t()}
          | {:error, Error.t(), RequestContext.t()}
  def accept(result, ctx, source) do
    {acceptance, facts} =
      Facts.collect(
        &Head.accept(mode(ctx.head_policy), bounds(ctx.head_policy), &1),
        &acceptance_fact(&1, &2, result, ctx, source)
      )

    accepted(acceptance, facts, result, ctx)
  end

  defp mode(nil), do: :off
  defp mode(%{mode: "global"}), do: :global
  defp mode(_policy), do: :local

  defp bounds(nil), do: :none
  defp bounds(%{mode: "global"}), do: :none

  defp bounds(policy),
    do: {option(policy.target), option(policy.minimum_height), policy.max_head_age_ms}

  defp acceptance_fact(:guarded, _facts, _result, ctx, _source), do: Admission.guarded?(ctx)

  defp acceptance_fact(:now_ms, _facts, _result, _ctx, _source),
    do: System.system_time(:millisecond)

  defp acceptance_fact(:header, _facts, %Success{} = response, _ctx, _source) do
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

  defp acceptance_fact(:advance, %{header: {:ok, height, _, header}}, _result, ctx, source),
    do: advance(ctx.head_policy, height, header["hash"], source)

  defp accepted(:check_published, _facts, result, ctx), do: Admission.accept(result, ctx)

  defp accepted({:refuse, reason}, _facts, _result, ctx),
    do: {:error, Admission.error(reason), ctx}

  defp accepted(:pass, _facts, result, ctx), do: {:ok, result, ctx}
  defp accepted({:reject, reason}, _facts, _result, ctx), do: reject(ctx, reason)

  defp accepted(
         :accept,
         %{now_ms: now, header: {:ok, height, timestamp, header}},
         response,
         ctx
       ) do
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

  @spec metadata(RequestContext.t()) :: map() | nil
  def metadata(%{head_policy: %{evidence: evidence}}), do: evidence
  def metadata(_), do: nil

  defp reject(ctx, reason) do
    policy = ctx.head_policy

    error =
      Error.new(-32_001, "Head policy could not establish an eligible block",
        category: :block_not_available,
        retriable?: true,
        breaker_penalty?: false,
        data: %{
          policy: "local",
          scope: "profile_chain_instance",
          reason: Head.reason_text(reason),
          minimum_height: policy.minimum_height,
          target_height: policy.target,
          max_head_age_ms: policy.max_head_age_ms
        }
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

  defp advance(%{floor: :unavailable}, _height, _hash, _source),
    do: {:error, :floor_unavailable}

  defp advance(policy, height, hash, source) do
    key = policy.key
    epoch = policy.floor.epoch
    fence = epoch.fence
    hash = String.downcase(hash)

    if generation() == policy.generation do
      next_epoch = %{fence: fence, source: source, revision: make_ref()}
      replacement = {:const, {key, height, hash, next_epoch}}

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
    else
      {:error, :floor_unavailable}
    end
  rescue
    ArgumentError -> {:error, :floor_unavailable}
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

      [{^key, height, hash, _} = old] ->
        case :ets.select_replace(@table, [
               {old, [], [{:const, {key, :fenced, {height, hash}, fresh_epoch()}}]}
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
        {height, hash} = restored_floor(remembered, published)
        :ets.select_replace(@table, [{old, [], [{:const, {key, height, hash, epoch}}]}])

      _ ->
        :ok
    end
  end

  defp restored_floor({height, _hash}, %{"height" => published, "hash" => hash})
       when is_nil(height) or published > height,
       do: {published, String.downcase(hash)}

  defp restored_floor(remembered, _publication), do: remembered

  defp fresh_epoch, do: %{fence: make_ref(), source: nil, revision: make_ref()}

  defp generation do
    :ets.lookup_element(@table, :generation, 2)
  end

  defp reference_height(profile, chain_id) do
    case HeadEvidence.snapshot(profile, chain_id) do
      {:ok, %HeadSnapshot{qualification: :qualified, reference_height: height}} -> height
      _unavailable -> nil
    end
  end
end
