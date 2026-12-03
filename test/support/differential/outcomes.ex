defmodule Lasso.Test.Differential.Outcomes do
  @moduledoc """
  Names the outcomes a recorded session reached, so a differential run can show that it
  exercised each decision it claims to compare, and which tests did.

  Each outcome is read from what the session recorded: the telemetry its decisions emitted,
  the results traced writers returned, its physical arrivals, its answer and what its client
  received. Fixture notes count once the slowed writer's delay has passed.
  """

  @required [
    :recovery_started,
    :recovery_replaced,
    :recovery_declined,
    :head_accepted,
    :head_refused,
    :claim_served,
    :claim_retained_original,
    :claim_local_terminal,
    :signed_bytes_once,
    :caller_abandoned,
    :ws_disconnect_observed,
    :lookup_found,
    :lookup_not_found,
    :hedge_sent,
    :slowed_census,
    :slowed_decision,
    :slowed_capacity
  ]

  @doc "Outcomes a differential run must reach on each side."
  def required, do: @required

  @doc "Maps each outcome reached in the recording to the tests that reached it."
  def reached(recording) do
    from_sessions =
      for {label, sessions} <- recording.sessions,
          session <- sessions,
          outcome <- of(session),
          do: {outcome, label}

    from_notes =
      for {label, notes} <- recording.notes,
          {{:slowed, event}, count} when count > 0 <- notes,
          do: {slowed(event), label}

    (from_sessions ++ from_notes)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {outcome, labels} -> {outcome, labels |> Enum.uniq() |> Enum.sort()} end)
  end

  @doc "The outcomes one finished session reached."
  def of(session) do
    events = session.ledger |> Map.values() |> List.flatten()
    telemetry = for {:telemetry, :execute, [event, _m, metadata]} <- events, do: {event, metadata}
    arrivals = for {:arrival, _, _, _, _, _} = arrival <- events, do: arrival
    answered? = session.answer != :unfinished

    Enum.uniq(
      for(
        {[:lasso, :rpc, :null_recovery, :decision], %{reason: reason}} <- telemetry,
        do: recovery(reason)
      ) ++
        for(
          {[:lasso, :rpc, :transaction_lookup], %{result: result}} <- telemetry,
          do: lookup(result)
        ) ++
        Enum.flat_map(
          for({:returned, Lasso.RPC.HeadPolicy, :accept, k} <- events, do: k),
          &head/1
        ) ++
        claim(session.facts[:claim]) ++
        signed_bytes(session, arrivals) ++
        abandoned(session.received, answered?) ++
        disconnect(arrivals, answered?) ++
        hedge(session.identity)
    )
  end

  defp recovery(:proposed), do: :recovery_started
  defp recovery(:replaced), do: :recovery_replaced
  defp recovery(_declined), do: :recovery_declined

  defp lookup(:found), do: :lookup_found
  defp lookup(_result), do: :lookup_not_found

  # The local check refuses an answer by retrying elsewhere; an error is the publication guard.
  # An answer accepted with no head policy decided nothing.
  defp head({:ok, :local}), do: [:head_accepted]
  defp head({:ok, _mode}), do: []
  defp head({:retry, _mode}), do: [:head_refused]
  defp head({:error, _mode}), do: [:head_publication_refused]

  defp claim({:done, :served}), do: [:claim_served]
  defp claim({:done, :inconclusive}), do: [:claim_retained_original]
  defp claim({:done, :local_terminal}), do: [:claim_local_terminal]
  defp claim(_claim), do: []

  # A request classified by its signed bytes is sent once: exactly one upstream received it.
  defp signed_bytes(%{facts: %{classified_by: :signed_bytes}, method: method}, arrivals) do
    if Enum.count(arrivals, &(elem(&1, 3) == method)) == 1, do: [:signed_bytes_once], else: []
  end

  defp signed_bytes(_session, _arrivals), do: []

  defp abandoned(:abandoned, true), do: [:caller_abandoned]
  defp abandoned(_received, _answered?), do: []

  defp disconnect(arrivals, true) do
    if Enum.any?(arrivals, &match?({:arrival, _, :ws, _, _, {:disconnect, _}}, &1)),
      do: [:ws_disconnect_observed],
      else: []
  end

  defp disconnect(_arrivals, false), do: []

  defp hedge({:system, "stale-hedge", _method, _request}), do: [:hedge_sent]
  defp hedge(_identity), do: []

  defp slowed([:lasso, :rpc, :claim_audit, :census]), do: :slowed_census
  defp slowed([:lasso, :rpc, :claim_audit, :decision]), do: :slowed_decision
  defp slowed([:lasso, :rpc, :upstream_capacity]), do: :slowed_capacity
end
