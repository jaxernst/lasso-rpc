defmodule LeafParity.Inputs do
  @moduledoc """
  Deterministic inputs for the leaf comparison: the values the shell passes in ordinary
  traffic, and the malformed or out-of-type values an exported function still accepts.
  Nothing here reads a clock, so both builds see the same terms; times far in the past or
  future stand in for an expired or open deadline.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{AdmissionTerminal, AttemptIdentity, AttemptTerminal, Channel}
  alias Lasso.RPC.{RequestContext, RequestOptions, RequestTerminal}
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.HeadSuitability
  alias Lasso.Core.Support.ErrorResolution

  @past -1_000_000_000_000_000
  @future 1_000_000_000_000_000

  def past, do: @past
  def future, do: @future

  def safeties, do: [:replay_safe, :raw_transaction_broadcast, :subscription, :unknown]
  def certainties, do: [:dispatched, :indeterminate, :not_dispatched]

  def methods do
    ~w(eth_getBalance eth_call eth_getLogs eth_getBlockByNumber eth_getBlockReceipts
       eth_sendRawTransaction eth_sendRawTransactionSync eth_sendBundle eth_subscribe
       eth_chainId eth_getTransactionByHash debug_traceTransaction vendor_method)
  end

  def signed do
    "0x02f86c827a6980843b9aca00843b9aca0082520894" <>
      String.duplicate("11", 20) <>
      "8080c001a0" <> String.duplicate("11", 32) <> "a0" <> String.duplicate("22", 32)
  end

  def params do
    [
      nil,
      [],
      %{},
      [nil],
      ["0x1", "latest"],
      [signed()],
      [%{"txs" => [signed()]}],
      "0x",
      <<255>>,
      [%{"to" => "0x" <> String.duplicate("11", 20), "data" => "0x"}, "latest"],
      [%{"fromBlock" => "0x1", "toBlock" => "0x9"}],
      ["0x02" <> String.duplicate("ff", 110)],
      [[signed(), [signed()]]]
    ] ++
      for n <- [0, 0x7F, 0x80, 0xB7, 0xB8, 0xC0, 0xF7, 0xF8, 0xFF] do
        ["0x" <> Base.encode16(<<2, n, n, 0xC0>>, case: :lower)]
      end
  end

  def identity(safety \\ :replay_safe) do
    struct(AttemptIdentity,
      request_id: "leaf-request",
      attempt_id: "leaf-attempt",
      profile: "leaf",
      chain_id: 1,
      upstream_instance_id: "leaf-route",
      transport: :http,
      route_generation: 1,
      circuit_scope: :broad,
      circuit_epoch: 1,
      execution_safety: safety,
      classified_by: :registry,
      routing_intent: "priority",
      workload_key: "read",
      request_budget_ms: 1_000,
      candidate_admission_count: 1,
      dispatch_count: 1
    )
  end

  @categories [:deterministic, :ambiguous, :quota, :capability, :provider_failure, :local_safety]

  def facts do
    attempts =
      for safety <- [:replay_safe, :raw_transaction_broadcast, :unknown],
          identity = identity(safety),
          fact <-
            [
              struct(AttemptTerminal.Response,
                identity: identity,
                kind: :success,
                io_duration_us: 1_500
              )
            ] ++
              for(
                code <- [-32_602, -32_601, -32_005, -32_000, 3, -32_700],
                category <- @categories ++ [nil],
                do:
                  struct(AttemptTerminal.Response,
                    identity: identity,
                    kind: :application_error,
                    io_duration_us: 2_250,
                    error_code: code,
                    error_category: category
                  )
              ) ++
              [
                struct(AttemptTerminal.InvalidResponse,
                  identity: identity,
                  reason: :invalid_json,
                  io_duration_us: 700
                ),
                struct(AttemptTerminal.PredispatchFailure,
                  identity: identity,
                  reason: :local,
                  elapsed_us: 300
                )
              ] ++
              for(
                certainty <- certainties(),
                fact <- [
                  struct(AttemptTerminal.TransportFailure,
                    identity: identity,
                    reason: :closed,
                    dispatch_certainty: certainty,
                    io_duration_us: 900
                  ),
                  struct(AttemptTerminal.TransportFailure,
                    identity: identity,
                    reason: :timeout,
                    dispatch_certainty: certainty
                  ),
                  struct(AttemptTerminal.Deadline,
                    identity: identity,
                    dispatch_certainty: certainty,
                    censoring_boundary_us: 2_500
                  ),
                  struct(AttemptTerminal.Cancelled,
                    identity: identity,
                    reason: :caller_abandoned,
                    dispatch_certainty: certainty,
                    censoring_boundary_us: 1_200
                  )
                ],
                do: fact
              ),
          do: fact

    malformed = [
      struct(AttemptTerminal.Response, identity: nil, kind: :success, io_duration_us: 10),
      struct(AttemptTerminal.Response,
        identity: nil,
        kind: :application_error,
        io_duration_us: 10,
        error_code: -32_602,
        error_category: :deterministic
      ),
      struct(AttemptTerminal.Response,
        identity: identity(),
        kind: :application_error,
        io_duration_us: 10,
        error_code: 3.0,
        error_category: :deterministic
      ),
      struct(AttemptTerminal.Deadline, identity: nil, dispatch_certainty: :dispatched),
      struct(AttemptTerminal.Response, kind: :success),
      struct(AttemptTerminal.Response, identity: nil, kind: :partial, io_duration_us: 10),
      struct(AttemptTerminal.InvalidResponse, identity: nil, reason: :invalid_json),
      struct(AdmissionTerminal, reason: :capacity),
      struct(RequestTerminal.UpstreamResponse),
      struct(RequestTerminal.LocalSuccess),
      struct(RequestTerminal.LocalFailure),
      struct(RequestTerminal.Deadline, dispatch_certainty: :dispatched),
      struct(RequestTerminal.CallerAbandonment, dispatch_certainty: :indeterminate),
      struct(RequestTerminal.UnsafeIndeterminateExhaustion),
      struct(RequestTerminal.OrdinaryExhaustion),
      nil,
      :unknown,
      %{},
      %{dispatch_certainty: :not_dispatched},
      %{dispatch_certainty: :dispatched},
      %{dispatch_certainty: :indeterminate}
    ]

    attempts ++ malformed
  end

  def resolution(category, path \\ :code) do
    struct(ErrorResolution,
      category: category,
      baseline_category: category,
      baseline_path: path,
      fingerprint: "leaf",
      constraint_claim: :unknown
    )
  end

  def errors do
    plain =
      for {code, message, category} <- [
            {-32_602, "invalid params", :invalid_params},
            {-32_601, "the method does not exist", :method_not_found},
            {-32_000, "missing trie node", :block_not_available},
            {-32_005, "limit exceeded", :rate_limit},
            {-32_005, "response too large", :local_capacity_rejection},
            {-32_007, "Request timeout", :timeout},
            {-32_000, "fixture", :provider_error},
            {3, "execution reverted", :execution_revert},
            {-32_000, "nonce too low", :client_error},
            {-32_000, "cancelled", :cancelled}
          ],
          data <- [nil, %{reason: :fixture, retry_after_ms: 1_500}],
          do: JError.new(code, message, category: category, data: data, retriable?: true)

    resolved =
      for {category, path} <- [
            {:invalid_params, :code},
            {:invalid_params, :data_selector},
            {:execution_revert, :message},
            {:local_capacity_rejection, :code},
            {:client_error, :code},
            {:provider_error, :code}
          ],
          do: %{
            JError.new(-32_602, "fixture", category: category)
            | resolution: resolution(category, path)
          }

    malformed = [
      %JError{code: nil, message: nil},
      %JError{code: -32_000, message: 123, category: :provider_error},
      %JError{code: false, message: "false code", category: false},
      %JError{code: -32_601, message: "nil category", category: nil}
    ]

    [nil] ++ plain ++ resolved ++ malformed
  end

  def channel(instance \\ "leaf-route", transport \\ :http) do
    struct(Channel,
      profile: "leaf",
      chain_id: 1,
      provider_id: "leaf-provider",
      instance_id: instance,
      route_generation: 1,
      transport: transport
    )
  end

  def attempt(category, code \\ nil) do
    %{
      channel: %{
        profile: "leaf",
        provider_id: "leaf-provider",
        instance_id: "leaf-route",
        transport: :http,
        route_generation: 1
      },
      outcome: :error,
      category: category,
      code: code,
      exhaustion_category: category
    }
  end

  def envelope(method, opts \\ []) do
    envelope =
      Lasso.RPC.ExecutionEnvelope.new("leaf-request", method, Keyword.get(opts, :timeout, 1_000),
        started_at_us: Keyword.get(opts, :started_at_us, @future)
      )

    Enum.reduce(opts, envelope, fn
      {key, value}, envelope when key in [:dispatch_count, :dispatch_limit, :deadline_us] ->
        Map.put(envelope, key, value)

      _other, envelope ->
        envelope
    end)
  end

  def options(opts \\ []) do
    struct(
      RequestOptions,
      Keyword.merge(
        [profile: "leaf", strategy: :priority, request_origin: :client, timeout_ms: 1_000],
        opts
      )
    )
  end

  def context(method, opts \\ []) do
    put(
      %RequestContext{},
      [
        request_id: "leaf-request",
        chain_id: 1,
        method: method,
        routing_profile: "leaf",
        opts: options(),
        execution_envelope: envelope(method)
      ] ++ opts
    )
  end

  @decision_fields [
    :attempted_instance_transports,
    :phase_attempt_count,
    :retries,
    :repeated_error_categories,
    :attempted_channels,
    :possible_broadcasts,
    :budget_refusals,
    :budget_retry_at_ms,
    :non_budget_attempts,
    :refused_vendor_groups,
    :terminal_reason,
    :request_dispatch_certainty,
    :bypass_param_limits
  ]

  @doc """
  Sets request context fields, named as the leaf base names them, wherever this build keeps
  them: on the context itself in the leaf base, and the budget and decision fields in the
  context's decision state in the branch. A later field replaces an earlier one, and a field
  the context lacks is ignored, as `struct/2` does.
  """
  def put(ctx, fields) do
    if branch?() do
      {envelope, fields} = Keyword.pop_values(fields, :execution_envelope)
      {decisions, fields} = Keyword.split(fields, @decision_fields)
      ctx = Enum.reduce(envelope, ctx, &put_envelope(&2, &1))

      ctx = Enum.reduce(decisions, ctx, &put_decision(&2, &1))

      Enum.reduce(fields, ctx, fn {key, value}, ctx ->
        if Map.has_key?(ctx, key), do: Map.put(ctx, key, value), else: ctx
      end)
    else
      Enum.reduce(fields, ctx, fn {key, value}, ctx ->
        if Map.has_key?(ctx, key) or not is_struct(ctx), do: Map.put(ctx, key, value), else: ctx
      end)
    end
  end

  @doc "Whether this build keeps the budget and decision fields in a decision state."
  def branch?, do: Map.has_key?(%RequestContext{}, :request)

  defp put_envelope(ctx, %Lasso.RPC.ExecutionEnvelope{} = envelope) do
    request(ctx)
    |> Map.put(:budget, Lasso.RPC.BudgetView.budget(envelope))
    |> then(&Map.merge(ctx, %{request: &1, started_at_us: envelope.started_at_us}))
  end

  defp put_envelope(ctx, partial),
    do: Map.put(ctx, :request, Map.put(request(ctx), :budget, partial))

  # The branch counts the retry time from the millisecond the budget started in.
  defp put_decision(ctx, {:budget_retry_at_ms, at_ms}) when is_integer(at_ms) do
    since_start = at_ms - Integer.floor_div(ctx.started_at_us, 1_000)
    Map.put(ctx, :request, Map.put(request(ctx), :budget_retry_at_ms, since_start))
  end

  defp put_decision(ctx, {key, value}),
    do: Map.put(ctx, :request, Map.put(request(ctx), key, value))

  defp request(ctx) do
    case Map.get(ctx, :request) do
      %{} = request -> request
      nil -> LassoCore.Request.new(nil)
    end
  end

  def success(shape), do: struct(Success, id: 1, jsonrpc: "2.0", result_shape: shape)

  def head(evidence, band \\ 2), do: struct(HeadSuitability, evidence: evidence, band: band)

  def evidences do
    [
      %{},
      %{{"leaf-route", :http} => %{fresh?: true, height: 8}},
      %{{"leaf-route", :http} => %{fresh?: true, height: 12}},
      %{{"leaf-route", :http} => %{fresh?: false, height: 12}},
      %{{"peer", :http} => %{fresh?: true, height: 11}},
      %{
        {"peer", :http} => %{fresh?: true, height: 30},
        {"leaf-route", :ws} => %{fresh?: true, height: 30}
      },
      %{
        {"leaf-route", :http} => %{fresh?: true, height: 8},
        {"peer", :http} => %{fresh?: true, height: 10}
      },
      %{{"leaf-route", :http} => :unavailable, {"peer", :http} => %{fresh?: true, height: 10}},
      %{{"leaf-route", :http} => %{height: "10"}, {"peer", :ws} => %{fresh?: true, height: 10.0}}
    ]
  end

  @doc """
  One attempt's observations against a deadline of 100 µs: each kind, ties in one stamp,
  late and reused stamps and identifiers, and the malformed ones the reducer refuses.
  """
  def observations do
    response = %{kind: :response, event_us: 50, response_kind: :success, io_duration_us: 7}

    valid_observations() ++
      [
        %{id: 19, kind: :bogus, event_us: 1},
        %{id: 20, kind: :response, event_us: 1.5},
        response |> Map.delete(:io_duration_us) |> Map.put(:id, 21),
        response |> Map.put(:error_code, 1_099_511_627_776) |> Map.put(:id, 22),
        %{id: 1.0, kind: :send_started, event_us: 10},
        %{id: String.duplicate("i", 300), kind: :send_started, event_us: 10},
        response |> Map.put(:error_category, String.duplicate("c", 300)) |> Map.put(:id, 26),
        %{id: 27, kind: :transport_failure, event_us: 40, reason: :timeout},
        %{response | io_duration_us: -1} |> Map.put(:id, 28)
      ]
  end

  def valid_observations do
    response = %{kind: :response, event_us: 50, response_kind: :success, io_duration_us: 7}

    [
      %{id: 1, kind: :send_started, event_us: 10},
      %{id: 2, kind: :send_confirmed, event_us: 20},
      %{id: 3, kind: :not_dispatched, event_us: 5},
      %{id: 4, kind: :not_dispatched, event_us: 30},
      Map.put(response, :id, 5),
      Map.merge(response, %{
        id: 6,
        response_kind: :application_error,
        io_duration_us: 3,
        error_code: -32_000,
        error_category: :provider_error,
        retry_after_ms: 10
      }),
      Map.merge(response, %{id: "r", io_duration_us: 1}),
      %{id: 8, kind: :invalid_response, event_us: 60, reason: :invalid_json, io_duration_us: 2},
      %{id: 9, kind: :predispatch_failure, event_us: 15, reason: :connect_failure, elapsed_us: 4},
      %{
        id: 10,
        kind: :transport_failure,
        event_us: 40,
        reason: :timeout,
        certainty: :indeterminate,
        io_duration_us: 9
      },
      %{id: 11, kind: :transport_failure, event_us: 40, reason: :closed, certainty: :dispatched},
      %{
        id: 12,
        kind: :cancelled,
        event_us: 45,
        reason: :caller_abandoned,
        certainty: :not_dispatched,
        censoring_boundary_us: 1
      },
      %{
        id: 13,
        kind: :cancelled,
        event_us: 45,
        reason: :superseded,
        certainty: :dispatched,
        censoring_boundary_us: 3
      },
      %{id: 14, kind: :task_exit, event_us: 35},
      %{id: 17, kind: :predispatch_failure, event_us: 25, reason: :local, elapsed_us: 1},
      Map.merge(response, %{id: 15, event_us: 100}),
      Map.merge(response, %{id: 16, event_us: 99}),
      %{id: 5, kind: :send_confirmed, event_us: 20},
      %{id: 18, kind: :send_started, event_us: 12, certainty: :dispatched}
    ]
  end
end
