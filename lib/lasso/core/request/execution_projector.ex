defmodule Lasso.RPC.ExecutionProjector do
  @moduledoc """
  Canonical versioned policy projection for tagged execution facts. The rules live in
  `LassoCore.Projection`; this module reads the fact through `Lasso.RPC.ExecutionEnding`
  and returns the projection as a struct.
  """

  require LassoCore.Projection
  alias Lasso.RPC.ExecutionEnding
  alias LassoCore.Projection

  @enforce_keys [
    :version,
    :fallback_eligible,
    :recommended_action,
    :breaker_effect,
    :evidence_qualification,
    :diagnostic
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @spec project(struct(), 1) :: t()
  def project(fact, version \\ Projection.version())

  def project(fact, 1) do
    ending = ExecutionEnding.from_fact(fact)

    # A projection that weighs execution safety reads it from the attempt's identity, so a
    # fact without one raises rather than projecting as unclassified.
    if Projection.weighs_safety?(ending), do: fact.identity.execution_safety

    case Projection.project(ending, 1) do
      :unsupported -> unsupported(1)
      projection -> from_record(projection)
    end
  end

  def project(_fact, version), do: unsupported(version)

  @doc "Qualifies response usability without changing the committed transport fact."
  @spec qualify(t(), :accepted | :policy_rejected) :: t()
  def qualify(%__MODULE__{} = projection, :accepted), do: projection

  def qualify(%__MODULE__{diagnostic: :upstream_success} = projection, :policy_rejected),
    do: projection |> to_record() |> Projection.qualify(:policy_rejected) |> from_record()

  defp unsupported(version),
    do: raise(ArgumentError, "unsupported projector version: #{inspect(version)}")

  defp from_record(record) do
    %__MODULE__{
      version: Projection.projection(record, :version),
      fallback_eligible: Projection.projection(record, :fallback_eligible),
      recommended_action: Projection.projection(record, :recommended_action),
      breaker_effect: Projection.projection(record, :breaker_effect),
      evidence_qualification: Projection.projection(record, :evidence_qualification),
      diagnostic: Projection.projection(record, :diagnostic)
    }
  end

  defp to_record(%__MODULE__{} = projection) do
    Projection.projection(
      version: projection.version,
      fallback_eligible: projection.fallback_eligible,
      recommended_action: projection.recommended_action,
      breaker_effect: projection.breaker_effect,
      evidence_qualification: projection.evidence_qualification,
      diagnostic: projection.diagnostic
    )
  end
end
