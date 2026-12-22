defmodule Lasso.RPC.ExecutionProjector do
  @moduledoc """
  Canonical versioned policy projection for tagged execution facts. The rules and the
  projection's type live in `LassoCore.Projection`; this module reads the fact through
  `Lasso.RPC.ExecutionEnding`.
  """

  alias Lasso.RPC.{AttemptTerminal, ExecutionEnding}
  alias LassoCore.Projection

  @spec project(struct(), 1) :: Projection.t()
  def project(fact, version \\ Projection.version())

  def project(fact, 1) do
    ending = ExecutionEnding.from_fact(fact)

    # A projection that weighs execution safety reads it from the attempt's identity, so a
    # fact without one raises rather than projecting as unclassified.
    if Projection.weighs_safety?(ending), do: fact.identity.execution_safety

    case Projection.project(ending, 1) do
      :unsupported -> unsupported(1)
      projection -> breaker_effect(projection, fact)
    end
  end

  def project(_fact, version), do: unsupported(version)

  @doc "Qualifies response usability without changing the committed transport fact."
  @spec qualify(Projection.t(), :accepted | :policy_rejected) :: Projection.t()
  def qualify(projection, :accepted), do: projection

  def qualify(%{diagnostic: :upstream_success} = projection, :policy_rejected),
    do: Projection.qualify(projection, :policy_rejected)

  # Whether a reply fits the filter depends on what one caller asked, and the breaker is
  # shared by every caller and method, so a mismatch fails over without touching it.
  defp breaker_effect(projection, %AttemptTerminal.InvalidResponse{reason: :log_filter_mismatch}),
    do: %{projection | breaker_effect: :none}

  defp breaker_effect(projection, _fact), do: projection

  defp unsupported(version),
    do: raise(ArgumentError, "unsupported projector version: #{inspect(version)}")
end
