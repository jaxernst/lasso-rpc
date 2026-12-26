defmodule Lasso.Config.ProviderLine do
  @moduledoc """
  Expands a provider line into ordinary chain and provider entries before a profile is
  validated.

  A line lists `<provider>://<key>` entries, and `public` for the shipped free providers.
  It comes from `LASSO_PROVIDERS` for the public profile, or from a profile's top-level
  `providers` list, where an entry may also be a mapping with `url` and `only`. Each
  entry adds its provider on every chain it serves, or on the chains `only` names, with
  priority following the order of the list. Chain settings come from the shipped public
  profile; a chain or provider the profile writes itself wins over them.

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

  @doc "Returns `body` with its provider line expanded into `chains`, or unchanged without one."
  @spec expand(term(), String.t() | nil) :: term()
  def expand(body, slug) when is_map(body) do
    case line(body, slug) do
      nil ->
        body

      {path, items, chains} ->
        entries = parse(items, path)
        body |> Map.delete("providers") |> Map.put("chains", build(entries, chains))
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

  @doc """
  A warning for each chain the profile writes with a `chain_id` other than the one the line
  knows for that name, naming both, or with the chain id of another chain the line would set
  up. The line adds no providers to the first, and leaves out the second.
  """
  @spec chain_id_warnings(term(), String.t() | nil) :: [String.t()]
  def chain_id_warnings(body, slug) when is_map(body) do
    case line(body, slug) do
      nil ->
        []

      {path, items, chains} ->
        served = Enum.uniq(for entry <- parse(items, path), chain <- entry.chains, do: chain)

        for {name, own} <- Enum.sort(chains),
            known = if(name in served, do: other_chain_id(name, own)),
            id = own_id(name, own),
            left_out = Enum.filter(served -- Map.keys(chains), &(shipped_id(&1) == id)),
            known || left_out != [],
            do: chain_id_warning(slug, name, own, known, left_out)
    end
  catch
    # A profile with errors gives no warnings: loading it reports the error.
    {:invalid_profile_config, _path, _reason} -> []
  end

  def chain_id_warnings(_body, _slug), do: []

  defp chain_id_warning(slug, name, own, known, left_out) do
    id = own_id(name, own)
    also = Enum.join(left_out, ", ")

    case known do
      nil ->
        "Chain #{name} in profile #{slug} is chain #{id}, so the provider line leaves out " <>
          "#{also}, which has that chain id"

      known when left_out == [] ->
        "Chain #{name} in profile #{slug} sets chain_id #{id}, but the provider line's " <>
          "#{name} is chain #{known}, so the line adds no providers to it"

      known ->
        "Chain #{name} in profile #{slug} sets chain_id #{id}, but the provider line's " <>
          "#{name} is chain #{known}, so the line adds no providers to it and leaves out " <>
          "#{also}, which has that chain id"
    end
  end

  defp shipped_id(name), do: ProviderTable.chain_settings(name)["chain_id"]

  # The chain id of a chain the profile writes: its own, else the one the line knows.
  defp own_id(_name, %{"chain_id" => id}) when is_integer(id), do: id
  defp own_id(name, _own), do: shipped_id(name)

  # The chain id the line knows for `name` when the profile writes another one, else nil.
  defp other_chain_id(name, %{"chain_id" => id}) when is_integer(id) do
    case ProviderTable.chain_settings(name)["chain_id"] do
      known when is_integer(known) and known != id -> known
      _ -> nil
    end
  end

  defp other_chain_id(_name, _own), do: nil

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

        name in ProviderTable.public_chains() ->
          invalid!(
            "#{path}.only[#{index}]",
            "#{entry.id} has no #{name} chain; it serves #{Enum.join(Enum.sort(entry.chains), ", ")}"
          )

        true ->
          invalid!("#{path}.only[#{index}]", "expected a chain name")
      end
    end
  end

  # A line chain the profile doesn't write is left out when a chain the profile writes has its
  # chain id: a profile can't hold one chain id twice.
  defp build(entries, own) do
    own_ids = for {name, chain} <- own, id = own_id(name, chain), into: MapSet.new(), do: id

    line_names =
      for entry <- entries,
          name <- entry.chains,
          not Map.has_key?(own, name),
          not MapSet.member?(own_ids, shipped_id(name)),
          uniq: true,
          do: name

    names = Map.keys(own) ++ line_names

    for name <- names, chain = chain(name, entries, Map.get(own, name)), into: %{} do
      {name, chain}
    end
  end

  # A chain the profile writes keeps its own settings and providers; the line fills in the
  # rest, unless the profile gives the name another chain id. A chain left without providers
  # is dropped.
  defp chain(name, entries, own) when is_map(own) or is_nil(own) do
    own = own || %{}

    own_providers =
      case Map.get(own, "providers", []) do
        providers when is_list(providers) -> providers
        _ -> invalid!("chains.#{name}.providers", "expected list")
      end

    own_ids = for %{"id" => id} <- own_providers, do: id

    line =
      entries
      |> Enum.filter(&(name in &1.chains and is_nil(other_chain_id(name, own))))
      |> Enum.flat_map(&providers(&1, name))
      |> Enum.with_index(1)
      |> Enum.map(fn {provider, priority} -> Map.put(provider, "priority", priority) end)
      |> Enum.reject(&(&1["id"] in own_ids))

    case own_providers ++ line do
      [] ->
        nil

      providers ->
        name
        |> ProviderTable.chain_settings()
        |> merge(Map.delete(own, "providers"))
        |> Map.put("providers", providers)
    end
  end

  defp chain(_name, _entries, own), do: own

  defp providers(%{row: nil}, chain), do: ProviderTable.public_providers(chain)
  defp providers(%{row: row, key: key}, chain), do: [ProviderTable.provider(row, chain, key)]

  defp merge(shipped, own),
    do:
      Map.merge(shipped, own, fn
        _key, %{} = a, %{} = b -> merge(a, b)
        _key, _a, b -> b
      end)

  defp invalid!(path, reason), do: throw({:invalid_profile_config, path, reason})
end
