defmodule Lasso.RPC.Facts do
  @moduledoc "Answers a core rule's questions for facts, as `LassoCore.Facts` describes."

  @doc """
  Applies `rule` to the facts read so far, reading each fact it asks for with
  `read.(key, facts)`, until it answers with anything else.
  """
  @spec ask((LassoCore.Facts.t() -> term()), (atom(), LassoCore.Facts.t() -> term()), map()) ::
          term()
  def ask(rule, read, facts \\ %{}) do
    case rule.(facts) do
      {:read, key} -> ask(rule, read, Map.put(facts, key, read.(key, facts)))
      verdict -> verdict
    end
  end

  @doc "As `ask/3`, also returning the facts read."
  @spec collect((LassoCore.Facts.t() -> term()), (atom(), LassoCore.Facts.t() -> term()), map()) ::
          {term(), LassoCore.Facts.t()}
  def collect(rule, read, facts \\ %{}) do
    case rule.(facts) do
      {:read, key} -> collect(rule, read, Map.put(facts, key, read.(key, facts)))
      verdict -> {verdict, facts}
    end
  end
end
