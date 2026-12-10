defmodule Lasso.Config.HistoryCompatibility do
  @moduledoc false

  alias Lasso.RPC.HistoryFrom
  alias LassoCore.Analysis

  @default_cutoff 128
  @resources ~w(state logs blocks trace debug)a

  @spec provider(map(), map() | nil) :: map()
  def provider(provider, selection) do
    cutoff = if value(provider, :archival) in [false, "false"], do: cutoff(selection)
    caps_key = key(provider, :capabilities, key(provider, :id))
    capabilities = Map.get(provider, caps_key) || %{}
    limits_key = key(capabilities, :limits, caps_key)
    limits = Map.get(capabilities, limits_key) || %{}
    age = value(limits, :max_block_age)
    methods = value(limits, :block_age_methods) || []

    limits =
      Map.drop(limits, [:max_block_age, "max_block_age", :block_age_methods, "block_age_methods"])

    history_key = key(limits, :history_from, limits_key)

    limits =
      if Map.has_key?(limits, history_key) do
        limits
      else
        put_present(limits, history_key, declaration(cutoff, age, methods))
      end

    capabilities = put_present(capabilities, limits_key, limits)

    provider
    |> Map.drop([:archival, "archival"])
    |> put_present(caps_key, capabilities)
  end

  defp key(map, atom), do: key(map, atom, atom)

  defp key(map, atom, default) do
    string = Atom.to_string(atom)

    cond do
      Map.has_key?(map, atom) -> atom
      Map.has_key?(map, string) -> string
      is_atom(default) -> atom
      true -> string
    end
  end

  defp value(map, field), do: Map.get(map, key(map, field))

  defp cutoff(selection) when is_map(selection),
    do: value(selection, :archival_threshold) || @default_cutoff

  defp cutoff(_selection), do: @default_cutoff

  defp declaration(cutoff, age, methods) do
    # The old chain cutoff applied to at least one method in each resource.
    base = if is_integer(cutoff), do: Map.new(@resources, &{&1, cutoff}), else: %{}

    depths =
      if is_integer(age) do
        Enum.reduce(methods, base, fn method, acc ->
          resource = HistoryFrom.resource(Analysis.resource(method), method)
          Map.update(acc, resource, age, &min(&1, age))
        end)
      else
        base
      end

    Map.new(depths, fn {resource, depth} -> {Atom.to_string(resource), %{"age" => depth}} end)
  end

  defp put_present(map, key, value) when map_size(value) == 0, do: Map.delete(map, key)
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
