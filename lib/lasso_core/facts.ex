defmodule LassoCore.Facts do
  @moduledoc """
  How a core rule asks for a fact only when it reaches it.

  A rule takes a map of the facts read so far. While it needs one the map lacks, it answers
  `{:read, key}`; the shell reads that fact, adds it and asks again. A fact the rule never
  reaches is never read, so the shell reads exactly what the decision depends on, in the
  order the decision depends on it.
  """

  @type t :: %{optional(atom()) => term()}

  @doc "The fact under `key`, or the question to ask for it."
  @spec read(t(), atom()) :: {:ok, term()} | {:read, atom()}
  def read(facts, key) do
    case facts do
      %{^key => value} -> {:ok, value}
      _missing -> {:read, key}
    end
  end
end
