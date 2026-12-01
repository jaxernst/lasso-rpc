defmodule Lasso.Core.Support.ErrorClassification do
  @moduledoc """
  Error categorization, retriability assessment and penalty determination for errors from
  JSON-RPC responses, transport layers and providers. The rules and the category
  vocabulary are documented in `LassoCore.Classify`.
  """

  alias LassoCore.Classify

  defdelegate categorize(code, message), to: Classify
  defdelegate categorize(code, message, data), to: Classify
  @doc false
  defdelegate categorize_with_path(code, message, data \\ nil), to: Classify
  defdelegate categorize_with_claim(code, message, data \\ nil), to: Classify
  defdelegate invalid_request_plan_restriction?(code, message, data), to: Classify
  defdelegate quota_exhausted?(value), to: Classify
  defdelegate provider_billing?(message), to: Classify
  defdelegate retriable?(code, message), to: Classify
  defdelegate retriable?(code, message, data), to: Classify
  defdelegate breaker_penalty?(category), to: Classify
  defdelegate provider_health_failure?(category), to: Classify
  defdelegate retriable_for_category?(category), to: Classify
end
