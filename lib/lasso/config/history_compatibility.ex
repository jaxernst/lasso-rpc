defmodule Lasso.Config.HistoryCompatibility do
  @moduledoc false

  require Logger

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
        put_present(limits, history_key, declaration(cutoff, age, methods, value(provider, :id)))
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

  defp declaration(cutoff, age, methods, provider_id) do
    # The old chain cutoff applied to at least one method in each resource.
    base = if is_integer(cutoff), do: Map.new(@resources, &{&1, cutoff}), else: %{}
    depths = apply_method_limit(base, age, methods, provider_id)
    Map.new(depths, fn {resource, depth} -> {Atom.to_string(resource), %{"age" => depth}} end)
  end

  defp apply_method_limit(base, age, methods, provider_id) when is_integer(age) do
    covered = Enum.group_by(methods, &resource/1)
    defaults = Enum.group_by(Analysis.positional_methods(), &resource/1)

    {full, partial} =
      Enum.split_with(covered, fn {resource, methods} ->
        Enum.all?(Map.get(defaults, resource, []), &(&1 in methods))
      end)

    if partial != [] do
      resources = partial |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      entries = Enum.map_join(resources, ", ", &"#{&1}: {age: #{age}}")

      Logger.warning(
        "Provider #{inspect(provider_id)}: dropped partial max_block_age #{age} for " <>
          "#{Enum.join(resources, ", ")}; to apply it to the whole resource, write " <>
          "history_from: {#{entries}} under capabilities.limits"
      )
    end

    Enum.reduce(full, Map.drop(base, Enum.map(partial, &elem(&1, 0))), fn {resource, _}, depths ->
      Map.update(depths, resource, age, &min(&1, age))
    end)
  end

  defp apply_method_limit(base, _age, _methods, _provider_id), do: base

  defp resource(method), do: HistoryFrom.resource(Analysis.resource(method), method)

  defp put_present(map, key, value) when map_size(value) == 0, do: Map.delete(map, key)
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
