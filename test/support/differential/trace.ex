defmodule Lasso.Test.Differential.Trace do
  @moduledoc """
  Projects a recorded session onto the values two builds must agree on.

  Timing, identifiers and byte counts differ between any two runs, so they are left out.
  Routes are named by the fake upstream that serves them.

  An upstream that stays silent until its attempt deadline ends the attempt in one of two
  ways in the same build: the HTTP adapter's own receive timeout fires about a millisecond
  before the attempt owner's cutoff, and whichever is handled first decides between a
  transport timeout and a deadline ending. That choice carries on: a transport timeout
  counts one more retry, can let the request look for another candidate, files the attempt
  in the claim census as ambiguous rather than as no category, and answers `-32007` where a
  deadline answers `deadline_exhausted`. Both endings project to `:attempt_deadline`, and so
  do the census category that follows such an attempt and the retry count, exhaustion
  reason and exhaustion cause of a request whose last attempt ended that way. The
  differential cannot tell those two endings apart.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Response.Success

  @kept_keys ~w(kind reason dispatch_certainty error_code error_category code category
                execution_safety classified_by fallback_eligible recommended_action breaker_effect
                evidence_qualification diagnostic qualification outcome result decision mode
                eligibility attempt_kind audit_role vendor_relation status capacity_class
                exhaustion_cause dispatch_count candidate_admission_count retries
                request_origin transport)a

  def session(session, instances, upstreams) do
    names = %{instances: instances, upstreams: upstreams, profile: session.profile}

    %{
      label: session.label,
      method: session.method,
      answer: answer(session.answer),
      arrivals: Enum.reverse(session.arrivals),
      writes:
        session.events
        |> Enum.reverse()
        |> Enum.map(&write(&1, names))
        |> Enum.map_reduce(false, &after_deadline/2)
        |> elem(0)
    }
  end

  defp after_deadline({:breaker, _, _, {:attempt_deadline, _}, _} = write, _deadline?),
    do: {write, true}

  defp after_deadline({:breaker, _, _, _, _} = write, _deadline?), do: {write, false}

  defp after_deadline({:telemetry, [:lasso, :rpc, :claim_audit, :census] = event, keys}, true)
       when is_list(keys),
       do:
         {{:telemetry, event,
           List.keyreplace(keys, :category, 0, {:category, :attempt_deadline})}, true}

  defp after_deadline({:request_projection, terminal, route, _, origin, _, depth}, true) do
    terminal =
      case terminal do
        {module, keys} when is_list(keys) ->
          {module, List.keyreplace(keys, :reason, 0, {:reason, :attempt_deadline})}

        other ->
          other
      end

    {{:request_projection, terminal, route, :attempt_deadline, origin, :attempt_deadline, depth},
     true}
  end

  defp after_deadline(write, deadline?), do: {write, deadline?}

  defp answer({:return_from, {:ok, %Success{} = success, _ctx}}),
    do: {:ok, Success.decode_result(success)}

  defp answer({:return_from, {:ok, other, _ctx}}), do: {:ok, other}

  defp answer({:return_from, {:error, %JError{} = error, _ctx}}) do
    data = if is_map(error.data), do: error.data, else: %{}
    advice = retry_advice(Map.get(data, :retry_after_ms))

    case {error.code, error.category, error.retriable?, Map.get(data, :reason)} do
      {-32_007, :timeout, true, nil} -> {:error, :attempt_deadline, advice}
      {-32_000, :timeout, false, :deadline_exhausted} -> {:error, :attempt_deadline, advice}
      {code, category, retriable?, reason} -> {:error, code, category, retriable?, reason, advice}
    end
  end

  defp answer({:exception_from, {class, reason}}), do: {:raised, class, exception_name(reason)}
  defp answer(nil), do: :unfinished

  defp retry_advice(nil), do: :none
  defp retry_advice(ms) when is_integer(ms), do: {:seconds, div(ms + 999, 1_000)}
  defp retry_advice(_ms), do: :other

  defp exception_name(%{__struct__: module}), do: module
  defp exception_name(reason), do: reason

  defp write({Lasso.Core.Support.CircuitBreaker, :report_canonical, [receipt, fact, proj]}, n) do
    projection = if attempt_deadline?(fact), do: :attempt_deadline, else: struct_keys(proj, n)
    {:breaker, route(receipt.breaker_id, n), receipt.kind, fact(fact, n), projection}
  end

  defp write({Lasso.Providers.ProbeCoordinator, :probe_soon, [_chain, instance]}, n),
    do: {:probe, instance(instance, n)}

  defp write({Lasso.RPC.AttemptProjection, :process, [event | _]}, n),
    do: {:attempt_projection, struct_keys(event, n)}

  defp write({Lasso.RPC.ProviderKnowledge, :record_attempt, [ch, _ctx, f, q, opts]}, n),
    do: {:knowledge, channel(ch, n), fact(f, n), q, options(opts, n)}

  defp write({Lasso.RPC.ProviderKnowledge.ShadowAgreement, :observe, [_, ch, out, q, opts]}, n),
    do: {:shadow_observe, channel(ch, n), fact(out.fact, n), q, options(opts, n)}

  defp write({Lasso.RPC.ProviderKnowledge.ShadowAgreement, :record, [_ctx]}, _n),
    do: :shadow_record

  defp write({Lasso.RPC.ProviderKnowledge.AppliedEffects, :record_exclusion, [_, effect]}, n),
    do: {:exclusion, route(effect.route, n), effect.kind}

  defp write({Lasso.Core.Support.CredentialHealth, :observe_success, [instance]}, n),
    do: {:credential_success, instance(instance, n)}

  defp write({Lasso.Core.Support.CredentialHealth, :observe_failure, [attempt]}, n),
    do:
      {:credential_failure, Map.get(attempt, :error_category),
       instance(Map.get(attempt, :upstream_instance_id), n)}

  defp write({Lasso.RPC.Selection.Exhaustion, function, [_ctx, _candidates, reason]}, _n),
    do: {:exhaustion, function, reason}

  defp write({Lasso.RPC.RequestProjection, :record_and_enqueue, args}, n) do
    [terminal, _method, route, retries, origin, _account, extras] = args

    terminal =
      if attempt_deadline?(terminal), do: :attempt_deadline, else: struct_keys(terminal, n)

    {:request_projection, terminal, channel(route, n), retries, origin,
     Map.get(extras, :exhaustion_cause), Map.get(extras, :fallback_depth)}
  end

  defp write({Lasso.Core.Transport.UpstreamAdmission, :release, [_lease, reason]}, _n),
    do: {:release, reason}

  defp write({:telemetry, :execute, [event, _measurements, metadata]}, n),
    do: {:telemetry, event, flat_keys(metadata, n)}

  defp write({module, function, args}, _n), do: {:call, module, function, length(args)}

  defp fact(%{identity: identity} = fact, n) when is_map(identity) do
    if attempt_deadline?(fact),
      do: {:attempt_deadline, route({identity.upstream_instance_id, identity.transport}, n)},
      else: fact_fields(fact, n)
  end

  defp fact(other, n), do: struct_keys(other, n)

  defp attempt_deadline?(%{__struct__: module} = fact),
    do:
      short(module) == "Deadline" or
        (short(module) == "TransportFailure" and Map.get(fact, :reason) == :timeout)

  defp attempt_deadline?(_fact), do: false

  defp fact_fields(%{__struct__: module, identity: identity} = fact, n) do
    {short(module), route({identity.upstream_instance_id, identity.transport}, n),
     flat_keys(Map.from_struct(fact), n)}
  end

  defp struct_keys(%{__struct__: module} = value, n),
    do: {short(module), flat_keys(Map.from_struct(value), n)}

  defp struct_keys(other, n), do: flat_keys(other, n)

  defp flat_keys(map, n) when is_map(map) do
    map
    |> Enum.filter(fn {key, _} -> key in @kept_keys end)
    |> Enum.map(fn {key, value} -> {key, value(value, n)} end)
    |> Enum.sort()
  end

  defp flat_keys(other, _n), do: other

  defp options(opts, n) when is_list(opts) do
    opts
    |> Enum.map(fn
      {key, value} when is_atom(value) or is_boolean(value) -> {key, value}
      {key, value} when is_binary(value) -> {key, name(value, n)}
      {key, _value} -> {key, :value}
    end)
    |> Enum.sort()
  end

  defp options(_opts, _n), do: []

  defp value(value, _n) when is_atom(value) or is_boolean(value) or is_integer(value), do: value
  defp value(value, n) when is_binary(value), do: name(value, n)
  defp value(_value, _n), do: :value

  defp channel(%{provider_id: provider, transport: transport}, n),
    do: {name(provider, n), transport}

  defp channel(nil, _n), do: nil
  defp channel(_other, _n), do: :channel

  defp route({instance, transport}, n), do: {instance(instance, n), transport}
  defp route(other, _n), do: other

  defp instance(instance, n) when is_binary(instance) do
    case Map.fetch(n.instances, instance) do
      {:ok, provider} -> name(provider, n)
      :error -> catalog_name(instance, n)
    end
  end

  defp instance(other, _n), do: other

  defp catalog_name(instance, n) do
    case Lasso.Providers.Catalog.get_instance(instance) do
      {:ok, %{url: url}} -> Map.get(n.upstreams, url, :unknown_instance)
      _ -> :unknown_instance
    end
  end

  defp name(value, %{profile: value}), do: :profile
  defp name(value, _n), do: value

  defp short(module), do: module |> Module.split() |> List.last()
end
