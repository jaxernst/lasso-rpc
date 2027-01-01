defmodule Lasso.Config.ProviderLine do
  @moduledoc """
  Expands a provider line into ordinary chain and provider entries before a profile is
  validated.

  A line lists `<provider>://<key>` entries, and `public` for the shipped free providers.
  It comes from `LASSO_PROVIDERS` for the public profile, or from a profile's top-level
  `providers` list, where an entry may also be a mapping with `url` and `only`. Each
  entry adds its provider on every chain it serves, or on the chains `only` names, with
  priority following the order of the list. Providers are matched to a chain by its chain
  id. Chain settings come from the shipped public profile; a chain or provider the profile
  writes itself wins over them.

  `LASSO_PROVIDERS` replaces the providers the public profile file lists, so the default
  routes serve only the named providers.

  Errors name the entry's position and never its text, which can hold a key.
  """

  alias Lasso.Config.{ChainConfig, ProviderTable}
  alias Lasso.Core.Support.ConfiguredValues

  @env "LASSO_PROVIDERS"
  @entry_fields ["url", "only"]
  # Keys are hidden by the configured-value replacement, which recognizes a path segment
  # of 16 or more characters that isn't a plain word. Every provider in the table issues
  # keys it recognizes.
  @min_key_length 16
  # Older names a profile may still write in place of the ones the shipped profile uses.
  @older_names %{
    "aliases" => "url_aliases",
    "backfill_timeout" => "backfill_timeout_ms",
    "lag_threshold_blocks" => "lag_alert_threshold_blocks"
  }
  @older_websocket %{
    "subscribe_new_heads" => "subscribe_new_heads",
    "new_heads_timeout_ms" => "new_heads_staleness_threshold_ms"
  }

  @doc "Returns `body` with its provider line expanded into `chains`, or unchanged without one."
  @spec expand(term(), String.t() | nil) :: term()
  def expand(body, slug) when is_map(body) do
    case line(body, slug) do
      nil ->
        body

      {path, items, chains} ->
        entries = parse(items, path)
        body |> Map.delete("providers") |> Map.put("chains", build(entries, chains, path))
    end
  end

  def expand(body, _slug), do: body

  @doc """
  The chains whose providers all come from the line, which sleep until a client needs
  them: every chain `LASSO_PROVIDERS` sets up, and a profile's chains that list no
  providers of their own.
  """
  @spec sleeping_chains(term(), String.t() | nil) :: [String.t()]
  def sleeping_chains(body, slug) when is_map(body) do
    case line(body, slug) do
      nil ->
        []

      {path, _items, own} ->
        chains = expand(body, slug)["chains"]

        for {name, _chain} <- chains,
            path == @env or own_providers(Map.get(own, name)) == [],
            do: name
    end
  end

  def sleeping_chains(_body, _slug), do: []

  defp own_providers(%{"providers" => providers}) when is_list(providers), do: providers
  defp own_providers(_chain), do: []

  @doc """
  With `LASSO_PROVIDERS` set, a warning naming the providers the public profile file lists
  that the line leaves out and the shipped public profile doesn't have, such as the
  operator's own node. Ids only; nil when there are none.
  """
  @spec left_out_warning(term(), String.t() | nil) :: String.t() | nil
  def left_out_warning(body, "public") when is_map(body) do
    with env when is_binary(env) <- System.get_env(@env),
         false <- String.trim(env) == "",
         [_ | _] = left <-
           left_out(Map.get(body, "chains")) ++ own_line(Map.get(body, "providers")) do
      "#{@env} is set, so the public profile leaves out providers its file lists: " <>
        Enum.join(left, ", ")
    else
      _ -> nil
    end
  end

  def left_out_warning(_body, _slug), do: nil

  # The file's own provider line, named by position since an entry holds a key.
  defp own_line(items) when is_list(items),
    do: for({_item, index} <- Enum.with_index(items, 1), do: "providers[#{index}]")

  defp own_line(_items), do: []

  defp left_out(chains) when not is_map(chains), do: []

  defp left_out(chains) do
    shipped =
      for chain <- ProviderTable.public_chains(),
          provider <- ProviderTable.public_providers(chain),
          into: MapSet.new(),
          do: provider["id"]

    for {_name, %{"providers" => providers}} when is_list(providers) <- chains,
        %{"id" => id} when is_binary(id) <- providers,
        not MapSet.member?(shipped, id),
        uniq: true,
        do: id
  end

  defp line(body, slug) do
    env = System.get_env(@env)

    cond do
      slug == "public" and is_binary(env) and String.trim(env) != "" ->
        chains = Map.new(own_chains(body, slug), fn {name, chain} -> {name, settings(chain)} end)
        {@env, String.split(env, ","), chains}

      Map.has_key?(body, "providers") ->
        {"profile.#{slug}.providers", body["providers"], own_chains(body, slug)}

      true ->
        nil
    end
  end

  defp own_chains(body, slug) do
    case Map.get(body, "chains") do
      nil -> %{}
      chains when is_map(chains) -> chains
      _ -> invalid!("profile.#{slug}.chains", "expected mapping")
    end
  end

  defp settings(chain) when is_map(chain), do: Map.delete(chain, "providers")
  defp settings(chain), do: chain

  defp parse(items, path) when is_list(items) do
    entries =
      for {item, index} <- Enum.with_index(items, 1),
          entry <- entry(item, "#{path}[#{index}]"),
          do: entry

    if entries == [], do: invalid!(path, "lists no providers")

    case Enum.find(Enum.with_index(entries), fn {entry, index} ->
           Enum.any?(Enum.take(entries, index), &(&1.id == entry.id))
         end) do
      nil ->
        entries

      {entry, _index} ->
        invalid!(
          entry.path,
          "#{entry.id} is listed twice; list it once and use only to choose its chains"
        )
    end
  end

  defp parse(_items, path), do: invalid!(path, "expected a list")

  defp entry(text, path) when is_binary(text) do
    case String.trim(text) do
      "" -> if String.starts_with?(path, @env), do: [], else: invalid!(path, "empty entry")
      text -> [spec(text, nil, path)]
    end
  end

  defp entry(%{} = item, path) when not is_struct(item) do
    case Enum.find(Map.keys(item), &(&1 not in @entry_fields)) do
      nil -> :ok
      _field -> invalid!(path, "unsupported field; expected url and only")
    end

    case {item["url"], item["only"]} do
      {url, only} when is_binary(url) and is_list(only) and only != [] ->
        [spec(String.trim(url), only, path)]

      {url, nil} when is_binary(url) ->
        [spec(String.trim(url), nil, path)]

      {url, _only} when is_binary(url) ->
        invalid!(path <> ".only", "expected a nonempty list of chain names")

      _ ->
        invalid!(path <> ".url", "expected <provider>://<key> or public")
    end
  end

  defp entry(_item, path),
    do: invalid!(path, "expected <provider>://<key>, public, or a mapping with url and only")

  defp spec(text, only, path) do
    text = ChainConfig.substitute_env_vars(text)

    case ChainConfig.unresolved_env_vars(text) do
      [] -> :ok
      names -> invalid!(path, "unresolved environment variable #{Enum.join(names, ", ")}")
    end

    entry =
      case String.split(text, "://", parts: 2) do
        ["public"] -> %{id: "public", row: nil, key: nil, chains: ProviderTable.public_chains()}
        [name, key] -> keyed(ProviderTable.fetch(name), key, path)
        _ -> invalid!(path, "expected <provider>://<key> or public")
      end

    Map.merge(entry, %{path: path, chains: only(only, entry, path)})
  end

  defp keyed(nil, _key, path) do
    names = Enum.map_join(ProviderTable.rows(), ", ", & &1.id)
    invalid!(path, "unknown provider; expected one of #{names}, or public")
  end

  defp keyed(row, key, path) do
    cond do
      key == "" ->
        invalid!(path, "#{row.id} has an empty key")

      String.length(key) < @min_key_length ->
        invalid!(path, "#{row.id} key is shorter than #{@min_key_length} characters")

      key =~ ~r/^0x[0-9a-fA-F]*$/ ->
        invalid!(
          path,
          "#{row.id} key reads as 0x hex data, so Lasso couldn't hide it in replies and logs"
        )

      ConfiguredValues.repetitive_hex?(key) ->
        invalid!(
          path,
          "#{row.id} key is hex of fewer than 4 distinct digits, so Lasso couldn't hide it in " <>
            "revert data"
        )

      not hidden?(row, key) ->
        invalid!(
          path,
          "#{row.id} key is made only of letters and - _ . so Lasso couldn't hide it in " <>
            "replies and logs"
        )

      true ->
        %{id: row.id, row: row, key: key, chains: Map.keys(row.chains)}
    end
  end

  # Whether the configured-value replacement would hide the key in this row's addresses.
  defp hidden?(row, key) do
    provider = ProviderTable.provider(row, row.chains |> Map.keys() |> hd(), key)
    values = ConfiguredValues.of(%{url: provider["url"], ws_url: provider["ws_url"]})
    key in values or URI.encode(key, &URI.char_unreserved?/1) in values
  end

  defp only(nil, entry, _path), do: entry.chains

  defp only(names, entry, path) do
    for {name, index} <- Enum.with_index(names, 1) do
      cond do
        name in entry.chains ->
          name

        name in ProviderTable.chains() ->
          invalid!("#{path}.only[#{index}]", "#{entry.id} has no #{name} chain; #{serves(entry)}")

        true ->
          invalid!("#{path}.only[#{index}]", "expected a chain name; #{serves(entry)}")
      end
    end
  end

  # The first few chain names an entry's provider serves, for an error.
  defp serves(entry) do
    case Enum.split(Enum.sort(entry.chains), 6) do
      {names, []} ->
        "#{entry.id} serves #{Enum.join(names, ", ")}"

      {names, rest} ->
        "#{entry.id} serves #{Enum.join(names, ", ")} and #{length(rest)} more, listed in " <>
          "docs/CONFIGURATION.md under One-line provider setup"
    end
  end

  # Providers are matched to a chain by its chain id. A chain the profile writes gets, after
  # its own, the line's providers for its chain id; a line chain is added when no chain the
  # profile writes has its id or its name. A chain the profile writes that is left without
  # providers is refused. Under `LASSO_PROVIDERS` it is dropped instead, since the public
  # profile file's own providers aren't used.
  defp build(entries, own, path) do
    served = for entry <- entries, name <- entry.chains, uniq: true, do: name
    written_ids = MapSet.new(own, fn {name, chain} -> chain_id(name, chain) end)

    added =
      for name <- served,
          not Map.has_key?(own, name),
          not MapSet.member?(written_ids, shipped_id(name)),
          do: {name, nil}

    for {name, chain} <- Map.to_list(own) ++ added,
        chain = chain(name, served, entries, chain) || without_providers(name, path),
        into: %{},
        do: {name, chain}
  end

  # A chain keeps its own settings and providers. Settings it doesn't write, and the line's
  # providers, come from the shipped chain with its chain id.
  defp chain(name, served, entries, own) when is_map(own) or is_nil(own) do
    own = own || %{}
    id = chain_id(name, own)

    own_providers =
      case Map.get(own, "providers", []) do
        providers when is_list(providers) -> providers
        _ -> invalid!("chains.#{name}.providers", "expected list")
      end

    own_ids = for %{"id" => id} <- own_providers, do: id

    line =
      case Enum.find(served, &(shipped_id(&1) == id)) do
        nil ->
          []

        matched ->
          entries
          |> Enum.filter(&(matched in &1.chains))
          |> Enum.flat_map(&providers(&1, matched))
          |> Enum.with_index(1)
          |> Enum.map(fn {provider, priority} -> Map.put(provider, "priority", priority) end)
          |> Enum.reject(&(&1["id"] in own_ids))
      end

    case own_providers ++ line do
      [] ->
        nil

      providers ->
        ProviderTable.chains()
        |> Enum.find(&(shipped_id(&1) == id))
        |> ProviderTable.chain_settings()
        |> spell_like(own)
        |> merge(Map.delete(own, "providers"))
        |> Map.put("providers", providers)
    end
  end

  defp chain(name, _served, _entries, _own),
    do: invalid!("chains.#{name}", "expected mapping")

  defp without_providers(_name, @env), do: nil

  defp without_providers(name, _path) do
    invalid!(
      "chains.#{name}",
      "has no providers: it lists none, and the providers list serves no chain with its chain id"
    )
  end

  # A chain's id: the one it writes, else the shipped one for its name.
  defp chain_id(_name, %{"chain_id" => id}) when is_integer(id), do: id
  defp chain_id(name, _chain), do: shipped_id(name)

  defp shipped_id(name), do: ProviderTable.chain_settings(name)["chain_id"]

  defp providers(%{row: nil}, chain), do: ProviderTable.public_providers(chain)
  defp providers(%{row: row, key: key}, chain), do: [ProviderTable.provider(row, chain, key)]

  # A chain that writes its WebSocket settings under `monitoring` and `failover`, their older
  # places, gets the shipped ones there too, since validation refuses a mix of the two.
  defp spell_like(%{"websocket" => websocket} = shipped, own) do
    monitoring = if is_map(own["monitoring"]), do: own["monitoring"], else: %{}
    older = Map.values(@older_websocket)

    if not Map.has_key?(own, "websocket") and
         (Map.has_key?(own, "failover") or Enum.any?(older, &Map.has_key?(monitoring, &1))) do
      moved =
        for {name, older} <- @older_websocket, is_map_key(websocket, name), into: %{} do
          {older, websocket[name]}
        end

      shipped
      |> Map.delete("websocket")
      |> Map.put("failover", Map.get(websocket, "failover", %{}))
      |> Map.update("monitoring", moved, &Map.merge(&1, moved))
    else
      shipped
    end
  end

  defp spell_like(shipped, _own), do: shipped

  # A setting written under its older name replaces the shipped one under its current name.
  defp merge(shipped, own) do
    replaced = for {older, name} <- @older_names, Map.has_key?(own, older), do: name

    shipped
    |> Map.drop(replaced)
    |> Map.merge(own, fn
      _key, %{} = a, %{} = b -> merge(a, b)
      _key, _a, b -> b
    end)
  end

  defp invalid!(path, reason), do: throw({:invalid_profile_config, path, reason})
end
