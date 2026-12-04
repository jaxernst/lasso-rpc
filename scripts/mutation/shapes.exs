defmodule Mutation.Shapes do
  @any :__open_value__

  def types(beam) do
    {:ok, entries} = Code.Typespec.fetch_types(beam)
    Map.new(entries, fn {_visibility, {name, type, _arguments}} -> {name, type} end)
  end

  def shapes(types, name), do: expand(Map.fetch!(types, name), types) |> Enum.uniq()

  defp expand({:type, _, :union, arms}, types), do: Enum.flat_map(arms, &expand(&1, types))

  defp expand({:type, _, :tuple, args}, types) when is_list(args),
    do: Enum.map(product(Enum.map(args, &expand(&1, types))), &List.to_tuple/1)

  defp expand({:type, _, :boolean, []}, _), do: [false, true]
  defp expand({:atom, _, atom}, _), do: [atom]
  defp expand({:integer, _, value}, _), do: [value]
  defp expand({:user_type, _, name, []}, types), do: shapes(types, name)
  defp expand(_open_values, _), do: [@any]

  defp product([]), do: [[]]
  defp product([first | rest]), do: for(x <- first, tail <- product(rest), do: [x | tail])
end
