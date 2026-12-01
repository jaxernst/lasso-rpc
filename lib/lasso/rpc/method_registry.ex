defmodule Lasso.RPC.MethodRegistry do
  @moduledoc """
  Canonical registry of Ethereum JSON-RPC methods categorized by routing and
  capability concerns.

  A method's category informs execution safety and capability handling; it does
  not claim that every provider or chain exposes it. Provider support remains
  explicit capability evidence. The tables and rules live in `LassoCore.MethodKind`.
  """

  alias LassoCore.MethodKind

  @doc "Returns all standard method categories"
  defdelegate categories, to: MethodKind

  @doc "Returns flattened list of all standard methods"
  def all_methods, do: MethodKind.categories() |> Map.values() |> List.flatten() |> Enum.uniq()

  @doc "Returns methods in a specific category"
  defdelegate category_methods(category), to: MethodKind

  @doc "Returns the category for a given method"
  defdelegate method_category(method), to: MethodKind

  @doc "Methods whose payload or service state requires transaction routing."
  defdelegate send_methods, to: MethodKind

  @doc "Whether a method's support can be established by probing."
  defdelegate unverifiable?(method), to: MethodKind

  defdelegate unverifiable_methods, to: MethodKind

  @doc "Classify effects independently of provider support."
  defdelegate classify(method, params \\ []), to: MethodKind
end
