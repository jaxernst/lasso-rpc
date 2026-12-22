defmodule Lasso.RPC.ExecutionFact.WireTest do
  @moduledoc """
  The exact bytes the execution fact codec writes for every fact it carries, and the
  version-one wire it still reads.
  """
  use ExUnit.Case, async: true

  alias Lasso.RPC.{AdmissionTerminal, AttemptIdentity, AttemptTerminal, LateObservation}
  alias Lasso.RPC.{RequestTerminal, ExecutionFact.Codec}

  @identity_a ~S|{"attempt_id":"attempt-1","attempt_kind":"ordinary","candidate_admission_count":2,"chain_id":1,"circuit_epoch":3,"circuit_scope":"broad","classified_by":"default","dispatch_count":1,"execution_safety":"replay_safe","profile":"public","request_budget_ms":100,"request_id":"request-1","route_generation":7,"routing_intent":"default","subject_token":"account-token","transport":"http","upstream_instance_id":"instance-1","workload_key":"read"}|
  @identity_b ~S|{"attempt_id":"attempt-2","attempt_kind":"ordinary","candidate_admission_count":3,"chain_id":8453,"circuit_epoch":4,"circuit_scope":"intent","classified_by":"registry","dispatch_count":2,"execution_safety":"raw_transaction_broadcast","profile":"premium","request_budget_ms":2000,"request_id":"request-2","route_generation":9,"routing_intent":"transaction","subject_token":null,"transport":"ws","upstream_instance_id":"instance-2","workload_key":"send_raw_transaction"}|
  @request ~S|{"candidate_admission_count":2,"chain_id":1,"classified_by":"default","dispatch_count":1,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"}|
  @v1_identity_a ~S|{"attempt_id":"attempt-1","candidate_admission_count":2,"chain_id":1,"circuit_epoch":3,"circuit_scope":"broad","dispatch_count":1,"execution_safety":"replay_safe","profile":"public","request_budget_ms":100,"request_id":"request-1","route_generation":7,"routing_intent":"default","subject_token":"account-token","transport":"http","upstream_instance_id":"instance-1","workload_key":"read"}|
  @v1_request ~S|{"candidate_admission_count":2,"chain_id":1,"dispatch_count":1,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"}|

  test "version two writes these bytes for every fact and reads them back" do
    for {name, fact} <- written_facts() do
      json = Keyword.fetch!(written(), name)
      assert Codec.encode(fact) == {:ok, json}, "#{name}"
      assert Codec.decode(json) == {:ok, fact}, "#{name}"
    end

    assert Keyword.keys(written()) == Keyword.keys(written_facts())
  end

  test "version-one wire reads as these facts" do
    for {name, fact} <- version_one_facts() do
      assert Codec.decode(Keyword.fetch!(version_one(), name)) == {:ok, fact}, "#{name}"
    end

    assert Keyword.keys(version_one()) == Keyword.keys(version_one_facts())
  end

  test "version-one wire cannot carry an ambiguous response or another attempt kind" do
    ambiguous =
      String.replace(
        Keyword.fetch!(version_one(), :application_error),
        ~S|"quota"|,
        ~S|"ambiguous"|
      )

    exploration =
      String.replace(
        Keyword.fetch!(version_one(), :attempt_deadline),
        ~S|"attempt_id":"attempt-1",|,
        ~S|"attempt_id":"attempt-1","attempt_kind":"exploration",|
      )

    assert Codec.decode(ambiguous) == {:error, :invalid_fact}
    assert Codec.decode(exploration) == {:error, :invalid_fact}
  end

  test "every enumerated value writes its own name and reads back" do
    identity = &AttemptIdentity.new(Keyword.put(identity_attrs(), &1, &2))
    request = fn field, value -> Keyword.put(req(), field, value) end
    sent = &Keyword.put(req(), :dispatch_count, if(&1 == :not_dispatched, do: 0, else: 1))

    table = [
      {["reason"],
       ~w(deadline candidate_budget_exhausted dispatch_budget_exhausted duplicate_dispatch circuit_open admission_unavailable local_capacity policy unsupported_transport invalid_request caller_abandoned),
       &AdmissionTerminal.new(Keyword.put(admission_attrs(), :reason, &1))},
      {["reason"],
       ~w(encode request_build connect_failure pool_unavailable not_connected invalid_frame dial_refused local),
       &AttemptTerminal.PredispatchFailure.new(a(), &1, 2)},
      {["kind"], ~w(success application_error),
       fn
         :success ->
           AttemptTerminal.Response.new(a(), :success, 12)

         kind ->
           AttemptTerminal.Response.new(a(), kind, 12,
             error_code: -32_000,
             error_category: :quota
           )
       end},
      {["error_category"],
       ~w(deterministic ambiguous quota capability provider_failure local_safety),
       &AttemptTerminal.Response.new(a(), :application_error, 12,
         error_code: -32_000,
         error_category: &1
       )},
      {["reason"],
       ~w(invalid_json invalid_envelope unsupported_version id_mismatch unexpected_notification unexpected_batch log_address_mismatch),
       &AttemptTerminal.InvalidResponse.new(a(), &1, 14)},
      {["reason"], ~w(connection closed timeout protocol tls dns local_capacity unknown),
       &AttemptTerminal.TransportFailure.new(a(), &1, :dispatched)},
      {["dispatch_certainty"], ~w(not_dispatched indeterminate dispatched),
       &AttemptTerminal.Deadline.new(a(), &1, 0)},
      {["reason"], ~w(caller_abandoned socket_closed owner_shutdown superseded),
       &AttemptTerminal.Cancelled.new(a(), &1, :not_dispatched, 0)},
      {["reason"],
       ~w(invalid_request unsupported_method configuration capacity block_publication internal),
       &RequestTerminal.LocalFailure.new(req(), &1)},
      {["dispatch_certainty"], ~w(not_dispatched indeterminate dispatched),
       &RequestTerminal.Deadline.new(sent.(&1), &1)},
      {["dispatch_certainty"], ~w(not_dispatched indeterminate dispatched),
       &RequestTerminal.CallerAbandonment.new(sent.(&1), &1)},
      {["reason"],
       ~w(providers_exhausted candidate_budget_exhausted dispatch_budget_exhausted admission_unavailable),
       &RequestTerminal.OrdinaryExhaustion.new(req(), &1)},
      {["variant"],
       ~w(send_started send_confirmed not_dispatched response invalid_response transport_failure predispatch_failure cancelled task_exit),
       &LateObservation.new(
         request_id: "request-1",
         attempt_id: "attempt-1",
         kind: &1,
         elapsed_us: 1
       )},
      {["identity", "transport"], ~w(http ws),
       &AttemptTerminal.Deadline.new(identity.(:transport, &1), :dispatched, 0)},
      {["identity", "circuit_scope"], ~w(broad intent),
       &AttemptTerminal.Deadline.new(identity.(:circuit_scope, &1), :dispatched, 0)},
      {["identity", "execution_safety"],
       ~w(replay_safe raw_transaction_broadcast subscription unknown),
       &AttemptTerminal.Deadline.new(identity.(:execution_safety, &1), :dispatched, 0)},
      {["identity", "classified_by"], ~w(registry signed_bytes default),
       &AttemptTerminal.Deadline.new(identity.(:classified_by, &1), :dispatched, 0)},
      {["request", "execution_safety"],
       ~w(replay_safe raw_transaction_broadcast subscription unknown),
       &RequestTerminal.Deadline.new(request.(:execution_safety, &1), :dispatched)},
      {["request", "classified_by"], ~w(registry signed_bytes default),
       &RequestTerminal.Deadline.new(request.(:classified_by, &1), :dispatched)}
    ]

    for {path, names, build} <- table, name <- names do
      fact = build.(String.to_existing_atom(name))
      json = Codec.encode!(fact)
      assert get_in(Jason.decode!(json), path) == name, "#{inspect(path)} #{name}"
      assert Codec.decode(json) == {:ok, fact}, "#{inspect(path)} #{name}"
    end
  end

  defp written,
    do: [
      admission:
        ~S|{"candidate_admission_count":1,"dispatch_count":0,"elapsed_us":2,"observed_at":"2026-08-13T20:00:00Z","reason":"local_capacity","request":{"chain_id":1,"profile":"public","request_id":"request-1","routing_intent":"default","subject_token":null,"workload_key":"read"},"retry_after_ms":5,"schema":"lasso.execution-fact","stage":"admission","variant":"rejected","version":{"major":2,"minor":0}}|,
      predispatch_failure:
        ~S|{"elapsed_us":2,"identity":| <>
          @identity_a <>
          ~S|,"reason":"connect_failure","schema":"lasso.execution-fact","stage":"attempt","variant":"predispatch_failure","version":{"major":2,"minor":0}}|,
      success:
        ~S|{"error_category":null,"error_code":null,"identity":| <>
          @identity_a <>
          ~S|,"io_duration_us":12,"kind":"success","retry_after_ms":null,"schema":"lasso.execution-fact","stage":"attempt","variant":"response","version":{"major":2,"minor":0}}|,
      application_error:
        ~S|{"error_category":"ambiguous","error_code":-32000,"identity":| <>
          @identity_b <>
          ~S|,"io_duration_us":900,"kind":"application_error","retry_after_ms":250,"schema":"lasso.execution-fact","stage":"attempt","variant":"response","version":{"major":2,"minor":0}}|,
      invalid_response:
        ~S|{"identity":| <>
          @identity_a <>
          ~S|,"io_duration_us":14,"reason":"id_mismatch","schema":"lasso.execution-fact","stage":"attempt","variant":"invalid_response","version":{"major":2,"minor":0}}|,
      transport_failure:
        ~S|{"dispatch_certainty":"dispatched","identity":| <>
          @identity_b <>
          ~S|,"io_duration_us":1200000,"reason":"timeout","schema":"lasso.execution-fact","stage":"attempt","variant":"transport_failure","version":{"major":2,"minor":0}}|,
      attempt_deadline:
        ~S|{"censoring_boundary_us":30000,"dispatch_certainty":"indeterminate","identity":| <>
          @identity_a <>
          ~S|,"schema":"lasso.execution-fact","stage":"attempt","variant":"deadline","version":{"major":2,"minor":0}}|,
      cancelled:
        ~S|{"censoring_boundary_us":0,"dispatch_certainty":"not_dispatched","identity":| <>
          @identity_b <>
          ~S|,"reason":"caller_abandoned","schema":"lasso.execution-fact","stage":"attempt","variant":"cancelled","version":{"major":2,"minor":0}}|,
      upstream_response:
        ~S|{"attempt":{"error_category":null,"error_code":null,"identity":| <>
          @identity_a <>
          ~S|,"io_duration_us":12,"kind":"success","retry_after_ms":null,"stage":"attempt","variant":"response"},"request":| <>
          @request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"upstream_response","version":{"major":2,"minor":0}}|,
      local_success:
        ~S|{"request":{"candidate_admission_count":0,"chain_id":1,"classified_by":"default","dispatch_count":0,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"},"schema":"lasso.execution-fact","source":"published_block","stage":"request","variant":"local_success","version":{"major":2,"minor":0}}|,
      local_failure:
        ~S|{"reason":"configuration","request":| <>
          @request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"local_failure","version":{"major":2,"minor":0}}|,
      request_deadline:
        ~S|{"dispatch_certainty":"indeterminate","request":| <>
          @request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"deadline","version":{"major":2,"minor":0}}|,
      caller_abandonment:
        ~S|{"dispatch_certainty":"not_dispatched","request":{"candidate_admission_count":2,"chain_id":1,"classified_by":"default","dispatch_count":0,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"},"schema":"lasso.execution-fact","stage":"request","variant":"caller_abandonment","version":{"major":2,"minor":0}}|,
      unsafe_exhaustion:
        ~S|{"request":{"candidate_admission_count":3,"chain_id":8453,"classified_by":"registry","dispatch_count":2,"elapsed_us":1200000,"execution_safety":"raw_transaction_broadcast","observed_at":null,"profile":"premium","request_id":"request-2","routing_intent":"transaction","subject_token":null,"workload_key":"send_raw_transaction"},"schema":"lasso.execution-fact","stage":"request","variant":"unsafe_indeterminate_exhaustion","version":{"major":2,"minor":0}}|,
      ordinary_exhaustion:
        ~S|{"reason":"dispatch_budget_exhausted","request":| <>
          @request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"ordinary_exhaustion","version":{"major":2,"minor":0}}|,
      late_observation:
        ~S|{"attempt_id":"attempt-1","detail":"pool","elapsed_us":55,"request_id":"request-1","schema":"lasso.execution-fact","stage":"late_observation","variant":"send_confirmed","version":{"major":2,"minor":0}}|
    ]

  defp version_one,
    do: [
      admission:
        ~S|{"candidate_admission_count":1,"dispatch_count":0,"elapsed_us":2,"observed_at":"2026-08-13T20:00:00Z","reason":"local_capacity","request":{"chain_id":1,"profile":"public","request_id":"request-1","routing_intent":"default","subject_token":null,"workload_key":"read"},"retry_after_ms":5,"schema":"lasso.execution-fact","stage":"admission","variant":"rejected","version":{"major":1,"minor":0}}|,
      predispatch_failure:
        ~S|{"elapsed_us":2,"identity":| <>
          @v1_identity_a <>
          ~S|,"reason":"connect_failure","schema":"lasso.execution-fact","stage":"attempt","variant":"predispatch_failure","version":{"major":1,"minor":0}}|,
      success:
        ~S|{"error_category":null,"error_code":null,"identity":| <>
          @v1_identity_a <>
          ~S|,"io_duration_us":12,"kind":"success","retry_after_ms":null,"schema":"lasso.execution-fact","stage":"attempt","variant":"response","version":{"major":1,"minor":0}}|,
      application_error:
        ~S|{"error_category":"quota","error_code":-32005,"identity":| <>
          @v1_identity_a <>
          ~S|,"io_duration_us":900,"kind":"application_error","retry_after_ms":250,"schema":"lasso.execution-fact","stage":"attempt","variant":"response","version":{"major":1,"minor":0}}|,
      invalid_response:
        ~S|{"identity":| <>
          @v1_identity_a <>
          ~S|,"io_duration_us":14,"reason":"id_mismatch","schema":"lasso.execution-fact","stage":"attempt","variant":"invalid_response","version":{"major":1,"minor":0}}|,
      transport_failure:
        ~S|{"dispatch_certainty":"dispatched","identity":| <>
          @v1_identity_a <>
          ~S|,"io_duration_us":1200000,"reason":"timeout","schema":"lasso.execution-fact","stage":"attempt","variant":"transport_failure","version":{"major":1,"minor":0}}|,
      attempt_deadline:
        ~S|{"censoring_boundary_us":30000,"dispatch_certainty":"indeterminate","identity":| <>
          @v1_identity_a <>
          ~S|,"schema":"lasso.execution-fact","stage":"attempt","variant":"deadline","version":{"major":1,"minor":0}}|,
      cancelled:
        ~S|{"censoring_boundary_us":0,"dispatch_certainty":"not_dispatched","identity":| <>
          @v1_identity_a <>
          ~S|,"reason":"caller_abandoned","schema":"lasso.execution-fact","stage":"attempt","variant":"cancelled","version":{"major":1,"minor":0}}|,
      upstream_response:
        ~S|{"attempt":{"error_category":null,"error_code":null,"identity":| <>
          @v1_identity_a <>
          ~S|,"io_duration_us":12,"kind":"success","retry_after_ms":null,"stage":"attempt","variant":"response"},"request":| <>
          @v1_request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"upstream_response","version":{"major":1,"minor":0}}|,
      local_success:
        ~S|{"reason":"published_block","request":{"candidate_admission_count":0,"chain_id":1,"dispatch_count":0,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"},"schema":"lasso.execution-fact","stage":"request","variant":"local_success","version":{"major":1,"minor":0}}|,
      local_failure:
        ~S|{"reason":"configuration","request":| <>
          @v1_request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"local_failure","version":{"major":1,"minor":0}}|,
      request_deadline:
        ~S|{"dispatch_certainty":"indeterminate","request":| <>
          @v1_request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"deadline","version":{"major":1,"minor":0}}|,
      caller_abandonment:
        ~S|{"dispatch_certainty":"not_dispatched","request":{"candidate_admission_count":2,"chain_id":1,"dispatch_count":0,"elapsed_us":50000,"execution_safety":"replay_safe","observed_at":"2026-08-13T20:00:00Z","profile":"public","request_id":"request-1","routing_intent":"default","subject_token":"account-token","workload_key":"read"},"schema":"lasso.execution-fact","stage":"request","variant":"caller_abandonment","version":{"major":1,"minor":0}}|,
      unsafe_exhaustion:
        ~S|{"request":{"candidate_admission_count":3,"chain_id":8453,"dispatch_count":2,"elapsed_us":1200000,"execution_safety":"raw_transaction_broadcast","observed_at":null,"profile":"premium","request_id":"request-2","routing_intent":"transaction","subject_token":null,"workload_key":"send_raw_transaction"},"schema":"lasso.execution-fact","stage":"request","variant":"unsafe_indeterminate_exhaustion","version":{"major":1,"minor":0}}|,
      ordinary_exhaustion:
        ~S|{"reason":"dispatch_budget_exhausted","request":| <>
          @v1_request <>
          ~S|,"schema":"lasso.execution-fact","stage":"request","variant":"ordinary_exhaustion","version":{"major":1,"minor":0}}|,
      late_observation:
        ~S|{"attempt_id":"attempt-1","detail":"pool","elapsed_us":55,"request_id":"request-1","schema":"lasso.execution-fact","stage":"late_observation","variant":"send_confirmed","version":{"major":1,"minor":0}}|
    ]

  defp a, do: AttemptIdentity.new(identity_attrs())

  defp identity_attrs,
    do: [
      request_id: "request-1",
      attempt_id: "attempt-1",
      profile: "public",
      subject_token: "account-token",
      chain_id: 1,
      upstream_instance_id: "instance-1",
      transport: :http,
      route_generation: 7,
      circuit_scope: :broad,
      circuit_epoch: 3,
      execution_safety: :replay_safe,
      routing_intent: "default",
      workload_key: "read",
      request_budget_ms: 100,
      candidate_admission_count: 2,
      dispatch_count: 1
    ]

  defp b,
    do:
      AttemptIdentity.new(
        request_id: "request-2",
        attempt_id: "attempt-2",
        profile: "premium",
        chain_id: 8453,
        upstream_instance_id: "instance-2",
        transport: :ws,
        route_generation: 9,
        circuit_scope: :intent,
        circuit_epoch: 4,
        execution_safety: :raw_transaction_broadcast,
        classified_by: :registry,
        routing_intent: "transaction",
        workload_key: "send_raw_transaction",
        request_budget_ms: 2_000,
        candidate_admission_count: 3,
        dispatch_count: 2
      )

  defp req,
    do: [
      request_id: "request-1",
      profile: "public",
      subject_token: "account-token",
      chain_id: 1,
      execution_safety: :replay_safe,
      routing_intent: "default",
      workload_key: "read",
      elapsed_us: 50_000,
      candidate_admission_count: 2,
      dispatch_count: 1,
      observed_at: "2026-08-13T20:00:00Z"
    ]

  defp raw(extra),
    do:
      [
        request_id: "request-2",
        profile: "premium",
        chain_id: 8453,
        execution_safety: :raw_transaction_broadcast,
        routing_intent: "transaction",
        workload_key: "send_raw_transaction",
        elapsed_us: 1_200_000,
        candidate_admission_count: 3,
        dispatch_count: 2
      ] ++ extra

  defp admission, do: AdmissionTerminal.new(admission_attrs())

  defp admission_attrs,
    do: [
      request_id: "request-1",
      profile: "public",
      chain_id: 1,
      routing_intent: "default",
      workload_key: "read",
      reason: :local_capacity,
      candidate_admission_count: 1,
      dispatch_count: 0,
      elapsed_us: 2,
      retry_after_ms: 5,
      observed_at: "2026-08-13T20:00:00Z"
    ]

  defp success, do: AttemptTerminal.Response.new(a(), :success, 12)

  defp unsent,
    do: req() |> Keyword.put(:candidate_admission_count, 0) |> Keyword.put(:dispatch_count, 0)

  defp late,
    do:
      LateObservation.new(
        request_id: "request-1",
        attempt_id: "attempt-1",
        kind: :send_confirmed,
        elapsed_us: 55,
        detail: "pool"
      )

  defp written_facts,
    do: [
      admission: admission(),
      predispatch_failure: AttemptTerminal.PredispatchFailure.new(a(), :connect_failure, 2),
      success: success(),
      application_error:
        AttemptTerminal.Response.new(b(), :application_error, 900,
          error_code: -32_000,
          error_category: :ambiguous,
          retry_after_ms: 250
        ),
      invalid_response: AttemptTerminal.InvalidResponse.new(a(), :id_mismatch, 14),
      transport_failure:
        AttemptTerminal.TransportFailure.new(b(), :timeout, :dispatched,
          io_duration_us: 1_200_000
        ),
      attempt_deadline: AttemptTerminal.Deadline.new(a(), :indeterminate, 30_000),
      cancelled: AttemptTerminal.Cancelled.new(b(), :caller_abandoned, :not_dispatched, 0),
      upstream_response: RequestTerminal.UpstreamResponse.new(req(), success()),
      local_success: RequestTerminal.LocalSuccess.new(unsent(), :published_block),
      local_failure: RequestTerminal.LocalFailure.new(req(), :configuration),
      request_deadline: RequestTerminal.Deadline.new(req(), :indeterminate),
      caller_abandonment:
        RequestTerminal.CallerAbandonment.new(
          Keyword.put(req(), :dispatch_count, 0),
          :not_dispatched
        ),
      unsafe_exhaustion:
        RequestTerminal.UnsafeIndeterminateExhaustion.new(raw(classified_by: :registry)),
      ordinary_exhaustion:
        RequestTerminal.OrdinaryExhaustion.new(req(), :dispatch_budget_exhausted),
      late_observation: late()
    ]

  defp version_one_facts,
    do: [
      admission: admission(),
      predispatch_failure: AttemptTerminal.PredispatchFailure.new(a(), :connect_failure, 2),
      success: success(),
      application_error:
        AttemptTerminal.Response.new(a(), :application_error, 900,
          error_code: -32_005,
          error_category: :quota,
          retry_after_ms: 250
        ),
      invalid_response: AttemptTerminal.InvalidResponse.new(a(), :id_mismatch, 14),
      transport_failure:
        AttemptTerminal.TransportFailure.new(a(), :timeout, :dispatched,
          io_duration_us: 1_200_000
        ),
      attempt_deadline: AttemptTerminal.Deadline.new(a(), :indeterminate, 30_000),
      cancelled: AttemptTerminal.Cancelled.new(a(), :caller_abandoned, :not_dispatched, 0),
      upstream_response: RequestTerminal.UpstreamResponse.new(req(), success()),
      local_success: RequestTerminal.LocalSuccess.new(unsent(), :published_block),
      local_failure: RequestTerminal.LocalFailure.new(req(), :configuration),
      request_deadline: RequestTerminal.Deadline.new(req(), :indeterminate),
      caller_abandonment:
        RequestTerminal.CallerAbandonment.new(
          Keyword.put(req(), :dispatch_count, 0),
          :not_dispatched
        ),
      unsafe_exhaustion: RequestTerminal.UnsafeIndeterminateExhaustion.new(raw([])),
      ordinary_exhaustion:
        RequestTerminal.OrdinaryExhaustion.new(req(), :dispatch_budget_exhausted),
      late_observation: late()
    ]
end
