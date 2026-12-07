defmodule Lasso.Test.CoreData do
  @moduledoc false

  def check!(term) do
    unless plain?(term), do: raise(ArgumentError, "core inputs must be plain data")
    term
  end

  defp plain?(term) when is_function(term) or is_pid(term) or is_port(term) or is_reference(term),
    do: false

  defp plain?(%{__struct__: tag} = term) when is_atom(tag) do
    (tag == MapSet or LassoCore.Purity.core?(tag)) and plain?(Map.delete(term, :__struct__))
  end

  defp plain?(%{__struct__: _tag}), do: false
  defp plain?(term) when is_map(term), do: Enum.all?(:maps.to_list(term), &plain?/1)
  defp plain?(term) when is_tuple(term), do: Enum.all?(Tuple.to_list(term), &plain?/1)
  defp plain?([head | tail]), do: plain?(head) and plain?(tail)
  defp plain?(_term), do: true
end
