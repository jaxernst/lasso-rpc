defmodule Lasso.Core.Support.ErrorResolution do
  @moduledoc """
  Body-free resolution of an error claim and its existing control consequences.

  Classification provenance describes how a claim was interpreted, not whether
  the upstream's claim is true. Retryability is separate from execution safety;
  the execution projector owns permission to send. Provider health consequences
  are independent from both retryability and the shared control category.

  The record retains no message, response data, request parameters or credentials.
  Its scope is attribution, not qualified capability evidence or a learned bound.
  `constraint_claim` describes the matched static rule. Provider overrides and
  legacy records have an unknown dimension; no learner admission follows from it.
  """

  @enforce_keys [
    :code,
    :category,
    :control_category,
    :shared_control?,
    :classification_path,
    :baseline_category,
    :baseline_path,
    :retriable?,
    :breaker_penalty?,
    :provider_health_failure?,
    :scope
  ]
  defstruct @enforce_keys ++ [constraint_claim: :unknown]

  @type constraint_claim :: :unknown | :block_span | :result_volume

  @type t :: %__MODULE__{
          code: integer() | nil,
          category: atom(),
          control_category: atom(),
          shared_control?: boolean(),
          classification_path: atom(),
          baseline_category: atom(),
          baseline_path: atom(),
          constraint_claim: constraint_claim(),
          retriable?: boolean(),
          breaker_penalty?: boolean(),
          provider_health_failure?: boolean(),
          scope: %{
            profile: binary() | nil,
            chain_id: integer() | nil,
            provider_id: binary() | nil
          }
        }

  @doc "Projects the compatible classifier result without exposing resolution metadata."
  @spec classification(t()) :: map()
  def classification(%__MODULE__{} = resolution) do
    Map.take(resolution, [:category, :control_category, :retriable?, :breaker_penalty?])
  end

  @doc "Maps a resolved control category into the canonical application-error vocabulary."
  @spec application_category(atom()) :: atom()
  defdelegate application_category(category), to: LassoCore.Classify
end
