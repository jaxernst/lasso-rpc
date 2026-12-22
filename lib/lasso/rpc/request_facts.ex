defmodule Lasso.RPC.RequestFacts do
  @moduledoc """
  Block facts and the head reference captured when a selection phase starts.

  Facts describe the request the phase selected for, independently of
  archival permission; `method` is that selection method. The reference is the
  qualified snapshot the phase's selection used, bound to the phase's profile,
  chain and head scope and kept with its expiry and spread.
  `captured_at_ms` is when this request captured it, distinct from when the
  snapshot was computed. Every dispatch of the phase, including a delayed
  retry, evaluates that same reference instead of reading a newer head.
  Nothing here admits evidence into learners or changes routing.
  """

  alias Lasso.Observations.{HeadReference, HeadSnapshot}
  alias Lasso.RPC.RoutingPlan

  @enforce_keys [
    :profile,
    :chain_id,
    :scope_id,
    :method,
    :block_facts,
    :reference,
    :captured_at_ms
  ]
  defstruct @enforce_keys

  @type unavailable ::
          :no_snapshot
          | :no_height
          | :uncorroborated
          | :ambiguous
          | :unavailable
          | :scope_mismatch
          | :future_dated
          | :expired
          | :invalid_reference

  @typedoc """
  `:qualified` is the only usable disposition. Spread is the snapshot's
  observed height spread and `observed_at_ms` the reference observation's time,
  each `:unknown` when the snapshot lacks it. They are provenance, not a
  tolerance: unknown provenance never stands for zero uncertainty.
  """
  @type head_reference ::
          {:qualified, HeadReference.t(),
           %{
             valid_through_ms: integer(),
             spread: non_neg_integer() | :unknown,
             observed_at_ms: integer() | :unknown
           }}
          | {:unavailable, unavailable()}

  @type t :: %__MODULE__{
          profile: String.t(),
          chain_id: pos_integer(),
          scope_id: tuple(),
          method: String.t(),
          block_facts: LassoCore.Analysis.block_facts(),
          reference: head_reference(),
          captured_at_ms: integer()
        }

  @type abstention ::
          unavailable()
          | :other_request
          | :before_capture
          | :other_reference
          | :negative_age
          | :unknown_height
          | :moving_tag
          | :range
          | :omitted
          | :unusable
          | :no_selector

  @spec capture(
          RoutingPlan.t(),
          String.t(),
          LassoCore.Analysis.block_facts(),
          HeadSnapshot.t() | :unavailable,
          integer()
        ) :: t()
  def capture(
        %RoutingPlan{} = plan,
        method,
        block_facts,
        head_snapshot,
        now_ms \\ System.system_time(:millisecond)
      ) do
    facts = %__MODULE__{
      profile: plan.profile,
      chain_id: plan.chain_id,
      scope_id: plan.head_scope.scope_id,
      method: method,
      block_facts: block_facts,
      reference: reference(head_snapshot, plan, now_ms),
      captured_at_ms: now_ms
    }

    diagnose_capture(facts, head_snapshot)
    facts
  end

  # Diagnostic only, not for merge: reports each capture with the snapshot it read.
  defp diagnose_capture(facts, head_snapshot) do
    snapshot =
      case head_snapshot do
        %HeadSnapshot{} = s ->
          %{
            computed_at_ms: s.computed_at_ms,
            valid_through_ms: s.valid_through_ms,
            qualification: s.qualification,
            reference_height: s.reference_height,
            reference_observed_at_ms: s.reference_observed_at_ms,
            revision: s.revision,
            scope_match: s.scope_id == facts.scope_id
          }

        other ->
          other
      end

    :telemetry.execute(
      [:lasso, :diagnostic, :request_facts_captured],
      %{now_ms: facts.captured_at_ms},
      %{chain_id: facts.chain_id, method: facts.method, facts: facts, snapshot: snapshot}
    )
  end

  @doc """
  The age of the request's fixed block at one dispatch, or the reason to
  abstain.

  The reference must satisfy observation <= snapshot computation <= request
  capture <= dispatch, and the dispatch must not be after its expiry. The
  caller's expected profile and chain must match; that rejects facts from
  another profile or chain but does not establish request identity. The
  request context and the consumer remain responsible for pairing these facts
  with the same method, selector and selection phase. An unknown height, a
  moving tag, a range and a negative age also abstain.
  """
  @spec historical_age(t(), %{profile: String.t(), chain_id: pos_integer()}, integer()) ::
          {:ok, non_neg_integer(), HeadReference.t()} | {:abstain, abstention()}
  def historical_age(
        %__MODULE__{profile: profile, chain_id: chain_id} = facts,
        %{profile: profile, chain_id: chain_id},
        dispatched_at_ms
      )
      when is_integer(dispatched_at_ms) do
    with {:ok, height} <- fixed_height(facts.block_facts),
         {:ok, head} <- dispatch_reference(facts, dispatched_at_ms) do
      age = head.height - height
      if age >= 0, do: {:ok, age, head}, else: {:abstain, :negative_age}
    end
  end

  def historical_age(%__MODULE__{}, _expected, _dispatched_at_ms), do: {:abstain, :other_request}

  @doc """
  Whether the lowest block the request names is a fixed number below the
  phase's qualified reference head. That block is a point selector, or the
  start of a valid range whose end is a fixed number at or after it or a
  moving tag. Without a qualified reference the answer is false.
  """
  @spec before_reference?(t() | nil) :: boolean()
  def before_reference?(%__MODULE__{reference: {:qualified, head, _}, block_facts: facts}) do
    case lowest_fixed_height(facts) do
      {:ok, height} -> height < head.height
      _ -> false
    end
  end

  def before_reference?(_facts), do: false

  @doc "Lowest fixed height of a point read or a well-formed range."
  @spec lowest_fixed_height(LassoCore.Analysis.block_facts()) :: {:ok, non_neg_integer()} | term()
  def lowest_fixed_height(%{range: {from, to}}) do
    with {:ok, lo} <- fixed_height(%{block: from}),
         true <- range_end?(to, lo) do
      {:ok, lo}
    else
      _ -> :none
    end
  end

  def lowest_fixed_height(facts), do: fixed_height(facts)

  defp range_end?({:number, hi}, lo), do: hi >= lo
  defp range_end?({:tag, :earliest, 0}, lo), do: lo == 0
  defp range_end?({:tag, _moving, nil}, _lo), do: true
  defp range_end?(:omitted, _lo), do: true
  defp range_end?(_unusable_or_hash, _lo), do: false

  @doc "Numeric requested point or full logs interval, without inferring an unavailable height from a head."
  @spec numeric_interval(LassoCore.Analysis.block_facts() | nil) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def numeric_interval(%{range: {from, to}}) do
    with {:ok, lo} <- fixed_height(%{block: from}),
         {:ok, hi} <- fixed_height(%{block: to}),
         true <- is_integer(lo) and lo >= 0 and is_integer(hi) and hi >= lo do
      {lo, hi}
    else
      _ -> nil
    end
  end

  def numeric_interval(facts) do
    case fixed_height(facts) do
      {:ok, height} when is_integer(height) and height >= 0 -> {height, height}
      _ -> nil
    end
  end

  defp dispatch_reference(%__MODULE__{reference: {:unavailable, reason}}, _at_ms),
    do: {:abstain, reason}

  defp dispatch_reference(
         %__MODULE__{reference: {:qualified, head, %{valid_through_ms: valid_through_ms}}} =
           facts,
         at_ms
       ) do
    cond do
      head.chain_id != facts.chain_id or head.scope_id != facts.scope_id ->
        {:abstain, :other_reference}

      at_ms < facts.captured_at_ms ->
        {:abstain, :before_capture}

      at_ms > valid_through_ms ->
        {:abstain, :expired}

      not HeadReference.valid_for_observation?(head, facts.chain_id, at_ms) ->
        {:abstain, :invalid_reference}

      true ->
        {:ok, head}
    end
  end

  defp fixed_height(%{block: {:number, height}}), do: {:ok, height}
  defp fixed_height(%{block: {:tag, :earliest, 0}}), do: {:ok, 0}
  defp fixed_height(%{block: {:hash, :unknown}}), do: {:abstain, :unknown_height}
  defp fixed_height(%{block: {:tag, _moving, nil}}), do: {:abstain, :moving_tag}
  defp fixed_height(%{block: reason}) when reason in [:omitted, :unusable], do: {:abstain, reason}
  defp fixed_height(%{range: {_from, _to}}), do: {:abstain, :range}
  defp fixed_height(_facts), do: {:abstain, :no_selector}

  defp reference(%HeadSnapshot{} = snapshot, plan, now_ms) do
    cond do
      snapshot.scope_id != plan.head_scope.scope_id ->
        {:unavailable, :scope_mismatch}

      snapshot.computed_at_ms > now_ms ->
        {:unavailable, :future_dated}

      now_ms > snapshot.valid_through_ms ->
        {:unavailable, :expired}

      true ->
        qualified_reference(snapshot, plan.chain_id, now_ms)
    end
  end

  defp reference(_unavailable, _plan, _now_ms), do: {:unavailable, :no_snapshot}

  # The reference's own timestamps must precede this request's capture: an
  # observation dated after the snapshot was computed is not accepted.
  defp qualified_reference(snapshot, chain_id, now_ms) do
    case HeadSnapshot.reference(snapshot) do
      {:ok, head} ->
        if HeadReference.valid_for_observation?(head, chain_id, now_ms),
          do:
            {:qualified, head,
             %{
               valid_through_ms: snapshot.valid_through_ms,
               spread: snapshot.spread || :unknown,
               observed_at_ms: head.observed_at_ms || :unknown
             }},
          else: {:unavailable, :invalid_reference}

      {:error, :unqualified} when snapshot.qualification == :qualified ->
        {:unavailable, :no_height}

      {:error, :unqualified} ->
        {:unavailable, snapshot.qualification}
    end
  end
end
