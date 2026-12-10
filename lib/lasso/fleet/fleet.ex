defmodule Lasso.Fleet do
  @moduledoc """
  Validates loaded profile documents and derives the immutable routing fleet.
  Budget counters and publication generations are attached by the catalog owner.
  """

  alias Lasso.Config.{ChainConfig, ObservationConfig}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Providers.{HeadEvidence, InstanceId, ProviderHeaders}
  alias Lasso.RPC.{BoundedIdentifier, RoutingPlan}

  defstruct [:documents, :profiles, :rows, :budgets, :head_scopes, warnings: []]

  @type t :: %__MODULE__{}
  @type violation :: %{
          profile: term(),
          chain: term(),
          provider: term(),
          field: term(),
          reason: term()
        }

  @spec build(term()) :: {:ok, t(), map()} | {:error, [violation()]}
  @doc "Builds a fleet from documents, optionally comparing it to a previous fleet."
  def build(documents) when is_list(documents), do: build(%{documents: documents})

  def build(%{documents: documents} = input) when is_list(documents) do
    with :ok <- validate_unique_profile_ids(documents),
         [] <- violations(documents, Map.get(input, :global_publication?, false)) do
      profiles =
        Map.new(documents, fn spec ->
          {spec.profile_id, Map.new(spec.chains, fn {_, chain} -> {chain.chain_id, chain} end)}
        end)

      fleet = derive(documents, profiles)
      {:ok, fleet, diff(Map.get(input, :previous), fleet)}
    else
      {:error, reason} -> {:error, [violation(nil, reason)]}
      failures -> {:error, failures}
    end
  rescue
    error -> {:error, [violation(nil, {error.__struct__, Exception.message(error)})]}
  catch
    {:fleet_violation, violation} -> {:error, [violation]}
  end

  def build(_input), do: {:error, [violation(nil, :invalid_profile_specs)]}

  defp violations(documents, global_publication?) do
    for spec <- documents,
        {:error, reason} <- [validate_profile_spec(spec, global_publication?)],
        do: locate_violation(spec, reason)
  end

  defp locate_violation(spec, reason) do
    result = violation(Map.get(spec, :profile_id), reason)
    chains = Map.get(spec, :chains, %{})

    case reason do
      :invalid_chain_id ->
        {name, _} =
          Enum.find(chains, fn {_, chain} ->
            chain_id = Map.get(chain, :chain_id)
            not (is_integer(chain_id) and chain_id > 0)
          end)

        %{result | chain: name}

      :duplicate_chain_id ->
        {id, _} =
          chains
          |> Enum.frequencies_by(fn {_, chain} -> chain.chain_id end)
          |> Enum.find(fn {_, count} -> count > 1 end)

        %{result | chain: id}

      :duplicate_provider_id ->
        Enum.find_value(chains, result, fn {name, chain} ->
          case Enum.find(Enum.frequencies_by(chain.providers, & &1.id), fn {_, count} ->
                 count > 1
               end) do
            {provider, _} -> %{result | chain: name, provider: provider}
            nil -> nil
          end
        end)

      :invalid_head_policy ->
        {name, _} =
          Enum.find(chains, fn {_, chain} ->
            not Lasso.RPC.HeadPolicy.valid_mode?(Map.get(chain, :head_policy, "off"))
          end)

        %{result | chain: name}

      :global_publication_unconfigured ->
        {name, _} =
          Enum.find(chains, fn {_, chain} -> Map.get(chain, :head_policy) == "global" end)

        %{result | chain: name}

      _ ->
        result
    end
  end

  defp violation(profile, reason) do
    {chain, provider, field} =
      case reason do
        {:invalid_provider_headers, chain, provider} ->
          {chain, provider, :headers}

        {:invalid_routing, path, _} ->
          {chain, field} = List.to_tuple(String.split(path, ".", parts: 2))
          {chain, nil, field}

        {:unresolved_env_vars, [{chain, [{provider, _} | _]}]} ->
          {chain, provider, :environment}

        {:invalid_chain_alias, chain, _} ->
          {chain, nil, :url_aliases}

        {:chain_alias_collides_with_chain_id, chain, _} ->
          {chain, nil, :url_aliases}

        :duplicate_provider_id ->
          {nil, nil, :provider_id}

        :invalid_chain_id ->
          {nil, nil, :chain_id}

        :duplicate_chain_id ->
          {nil, nil, :chain_id}

        :invalid_head_policy ->
          {nil, nil, :head_policy}

        :global_publication_unconfigured ->
          {nil, nil, :head_policy}

        {ArgumentError, "conflicting request_budget" <> _} ->
          {nil, nil, :request_budget}

        _ ->
          {nil, nil, nil}
      end

    %{profile: profile, chain: chain, provider: provider, field: field, reason: reason}
  end

  defp derive(documents, profiles) do
    rows =
      Enum.reduce(profiles, %{}, fn {profile, chains}, rows ->
        Enum.reduce(chains, rows, fn {chain_id, chain}, rows ->
          build_chain(rows, profile, chain_id, chain)
        end)
      end)

    {collisions, rows} = Map.pop(rows, :warnings, [])

    plans =
      for {{:routing_plan, profile, chain}, plan} <- rows, into: %{}, do: {{profile, chain}, plan}

    %__MODULE__{
      documents: documents,
      profiles: profiles,
      rows: rows,
      budgets: budgets(profiles),
      warnings: chain_warnings(profiles) ++ Enum.reverse(collisions),
      head_scopes: head_scopes_by_instance(plans)
    }
  end

  defp chain_warnings(profiles) do
    for {profile, chains} <- profiles,
        {chain_id, chain} <- chains,
        reason = chain_warning(chain.providers),
        not is_nil(reason),
        do: %{kind: :chain_config, profile: profile, chain: chain_id, reason: reason}
  end

  defp chain_warning([]), do: :no_providers

  defp chain_warning(providers) do
    if Enum.any?(providers, &(is_nil(&1.id) or is_nil(&1.name) or is_nil(&1.url))),
      do: :invalid_provider
  end

  defp diff(previous, fleet) do
    before =
      if previous, do: entities(previous), else: %{profiles: %{}, chains: %{}, providers: %{}}

    Map.new(entities(fleet), fn {kind, current} ->
      {kind, changes(Map.fetch!(before, kind), current)}
    end)
  end

  defp entities(fleet) do
    %{
      profiles: Map.new(fleet.documents, &{&1.profile_id, Map.delete(&1, :chains)}),
      chains:
        for(
          {profile, chains} <- fleet.profiles,
          {id, chain} <- chains,
          into: %{},
          do: {{profile, id}, chain}
        ),
      providers:
        for(
          {profile, chains} <- fleet.profiles,
          {id, chain} <- chains,
          provider <- chain.providers,
          into: %{},
          do: {{profile, id, provider.id}, provider}
        )
    }
  end

  defp changes(before, current) do
    previous_keys = Map.keys(before)
    current_keys = Map.keys(current)

    %{
      added: Enum.sort(current_keys -- previous_keys),
      removed: Enum.sort(previous_keys -- current_keys),
      changed:
        Enum.sort(
          for {key, value} <- current,
              Map.has_key?(before, key),
              Map.fetch!(before, key) != value,
              do: key
        )
    }
  end

  defp budgets(profiles) do
    for {profile, chains} <- profiles,
        {chain_id, chain} <- chains,
        provider <- chain.providers,
        config = UpstreamAdmission.normalize_budget(provider.request_budget),
        not is_nil(config),
        reduce: %{} do
      acc ->
        identity = InstanceId.derive(chain_id, provider)

        case Map.fetch(acc, identity) do
          {:ok, declared} when declared == config ->
            acc

          {:ok, _other} ->
            throw(
              {:fleet_violation,
               %{
                 profile: profile,
                 chain: chain_id,
                 provider: provider.id,
                 field: :request_budget,
                 reason: {ArgumentError, "conflicting request_budget for upstream #{identity}"}
               }}
            )

          :error ->
            Map.put(acc, identity, config)
        end
    end
  end

  defp build_chain(rows, profile, chain_id, chain) do
    {entries, rows} =
      Enum.map_reduce(chain.providers, rows, fn provider, rows ->
        instance_id =
          InstanceId.derive(chain_id, provider,
            profile_id: profile,
            sharing_mode: provider.sharing_mode
          )

        entry = %{
          instance_id: instance_id,
          provider_id: provider.id,
          name: provider.name,
          priority: provider.priority,
          capabilities: provider.capabilities,
          subscribe_new_heads: ChainConfig.should_subscribe_new_heads?(chain, provider),
          observes_heads?: ObservationConfig.resolve(chain, provider).background_observations
        }

        rows =
          rows
          |> put_instance(instance_id, profile, chain_id, chain, provider)
          |> Map.update({:instance_refs, instance_id}, [profile], fn refs ->
            if profile in refs, do: refs, else: [profile | refs]
          end)
          |> Map.put({:provider_instance_id, profile, chain_id, provider.id}, instance_id)

        {entry, rows}
      end)

    plan = build_routing_plan(rows, profile, chain_id, chain, entries)
    instances = Enum.map(entries, & &1.instance_id)

    rows
    |> Map.put({:profile_providers, profile, chain_id}, entries)
    |> Map.put({:routing_plan, profile, chain_id}, plan)
    |> Map.update({:chain_instances, chain_id}, Enum.uniq(instances), &Enum.uniq(&1 ++ instances))
  end

  defp put_instance(rows, instance_id, profile, chain_id, chain, provider) do
    key = {:instance, instance_id}

    case Map.fetch(rows, key) do
      :error ->
        Map.put(rows, key, instance_config(chain_id, chain, provider))

      {:ok, existing} ->
        if same_endpoints?(existing, provider) do
          rows
        else
          warning = %{
            reason: :instance_identity_collision,
            profile: profile,
            chain: chain_id,
            provider: provider.id,
            instance_id: instance_id
          }

          Map.update(rows, :warnings, [warning], &[warning | &1])
        end
    end
  end

  defp same_endpoints?(existing, provider) do
    Enum.all?([:url, :ws_url], fn field ->
      InstanceId.optional_normalize_url(Map.get(existing, field)) ==
        InstanceId.optional_normalize_url(Map.get(provider, field))
    end)
  end

  defp instance_config(chain_id, chain_config, provider) do
    identity_config =
      Map.take(provider, [
        :url,
        :ws_url,
        :api_key,
        :credentials,
        :headers,
        :auth_headers,
        :authorization
      ])

    provider
    |> Map.from_struct()
    |> Map.merge(%{
      chain_id: chain_id,
      block_time_ms: chain_config.block_time_ms,
      headers:
        ProviderHeaders.build(
          Map.take(Map.from_struct(provider), [:headers, :auth_headers, :api_key])
        ),
      mock?: provider.__mock__ == true,
      identity_config: identity_config,
      request_budget_identity: InstanceId.derive(chain_id, provider),
      canonical_config: %{
        id: provider.id,
        name: provider.name,
        url: provider.url,
        ws_url: provider.ws_url
      }
    })
  end

  defp build_routing_plan(
         rows,
         profile,
         chain_id,
         chain_config,
         provider_entries
       ) do
    providers =
      Enum.map(provider_entries, fn provider ->
        instance_config = Map.fetch!(rows, {:instance, provider.instance_id})

        config =
          Map.merge(instance_config, %{
            id: provider.provider_id,
            priority: provider.priority,
            capabilities: provider.capabilities,
            subscribe_new_heads: provider.subscribe_new_heads,
            name: provider.name || provider.provider_id
          })

        %{
          id: provider.provider_id,
          instance_id: provider.instance_id,
          routing_instance_id: BoundedIdentifier.encode(provider.instance_id),
          config: config,
          priority: provider.priority,
          capabilities: provider.capabilities,
          history_from: Lasso.RPC.HistoryFrom.of_capabilities(provider.capabilities),
          subscribe_new_heads: provider.subscribe_new_heads,
          observes_heads?: provider.observes_heads?,
          head_freshness_ms: route_head_freshness_ms(chain_config),
          transports: available_transports(config)
        }
      end)

    head_scope =
      Lasso.Observations.HeadScope.new(
        profile,
        chain_id,
        Enum.map(providers, & &1.instance_id),
        for(provider <- providers, provider.observes_heads?, do: provider.instance_id),
        HeadEvidence.policy(chain_config.block_time_ms)
      )

    %RoutingPlan{
      profile: profile,
      chain_id: chain_id,
      generation: 0,
      providers: providers,
      routing: chain_config.routing,
      provider_priorities: Map.new(providers, &{&1.id, &1.priority}),
      head_scope: head_scope
    }
  end

  defp route_head_freshness_ms(chain_config) do
    %{
      http: max(1, chain_config.monitoring.probe_interval_ms * 3),
      ws: max(1, chain_config.websocket.new_heads_timeout_ms)
    }
  end

  @doc false
  @spec available_transports(map()) :: [:http | :ws]
  def available_transports(instance) do
    []
    |> maybe_add_transport(:http, Map.get(instance, :url))
    |> maybe_add_transport(:ws, Map.get(instance, :ws_url))
  end

  defp maybe_add_transport(transports, transport, url) when is_binary(url),
    do: [transport | transports]

  defp maybe_add_transport(transports, _transport, _url), do: transports

  @doc false
  @spec head_scopes_by_instance(map()) :: map()
  def head_scopes_by_instance(routing_plans) when is_map(routing_plans) do
    routing_plans
    |> Map.values()
    |> Enum.reduce(%{}, fn %RoutingPlan{providers: providers, head_scope: head_scope}, acc ->
      Enum.reduce(providers, acc, fn provider, scopes_by_instance ->
        Map.update(
          scopes_by_instance,
          provider.instance_id,
          %{head_scope.scope_id => head_scope},
          &Map.put(&1, head_scope.scope_id, head_scope)
        )
      end)
    end)
    |> Map.new(fn {instance_id, scopes} ->
      {instance_id, scopes |> Map.values() |> Enum.sort_by(& &1.scope_id)}
    end)
  end

  defp validate_unique_profile_ids(profile_specs) do
    ids = Enum.map(profile_specs, &Map.get(&1, :profile_id))

    if Enum.all?(ids, &is_binary/1) and length(ids) == length(Enum.uniq(ids)) do
      :ok
    else
      {:error, :invalid_or_duplicate_profile_id}
    end
  end

  @doc false
  @spec validate_profile_spec(term(), boolean()) :: :ok | {:error, term()}
  def validate_profile_spec(
        %{
          scope: :system,
          profile_id: profile_id,
          slug: slug,
          chains: chains
        },
        global_publication?
      )
      when is_binary(profile_id) and is_binary(slug) and is_map(chains) do
    ids = Enum.map(chains, fn {_name, chain} -> Map.get(chain, :chain_id) end)

    cond do
      not Enum.all?(ids, &(is_integer(&1) and &1 > 0)) ->
        {:error, :invalid_chain_id}

      length(ids) != length(Enum.uniq(ids)) ->
        {:error, :duplicate_chain_id}

      Enum.any?(chains, fn {_, chain} ->
        provider_ids = Enum.map(chain.providers, & &1.id)
        length(provider_ids) != length(Enum.uniq(provider_ids))
      end) ->
        {:error, :duplicate_provider_id}

      Enum.any?(chains, fn {_, chain} ->
        not Lasso.RPC.HeadPolicy.valid_mode?(Map.get(chain, :head_policy, "off"))
      end) ->
        {:error, :invalid_head_policy}

      Enum.any?(chains, fn {_, chain} -> Map.get(chain, :head_policy) == "global" end) and
          not global_publication? ->
        {:error, :global_publication_unconfigured}

      true ->
        with :ok <- validate_chain_aliases(chains, MapSet.new(ids)),
             :ok <- validate_profile_routing(chains),
             :ok <- validate_profile_provider_placeholders(chains) do
          validate_profile_provider_headers(chains)
        end
    end
  end

  def validate_profile_spec(_, _), do: {:error, :invalid_profile_spec}

  defp validate_profile_routing(chains) do
    Enum.reduce_while(chains, :ok, fn {chain_name, chain}, :ok ->
      case ChainConfig.Routing.validate(Map.get(chain, :routing), chain.providers) do
        :ok ->
          {:cont, :ok}

        {:error, path, reason} ->
          {:halt, {:error, {:invalid_routing, "#{chain_name}.#{path}", reason}}}
      end
    end)
  end

  defp validate_profile_provider_placeholders(chains) do
    Enum.reduce_while(chains, :ok, fn {chain_name, chain}, :ok ->
      case ChainConfig.validate_no_unresolved_placeholders(chain) do
        :ok ->
          {:cont, :ok}

        {:error, {:unresolved_env_vars, providers}} ->
          {:halt, {:error, {:unresolved_env_vars, [{chain_name, providers}]}}}
      end
    end)
  end

  defp validate_profile_provider_headers(chains) do
    Enum.reduce_while(chains, :ok, fn {chain_name, chain}, :ok ->
      case Enum.find(chain.providers, &(ProviderHeaders.validate(&1) != :ok)) do
        nil -> {:cont, :ok}
        provider -> {:halt, {:error, {:invalid_provider_headers, chain_name, provider.id}}}
      end
    end)
  end

  defp validate_chain_aliases(chains, chain_ids) do
    aliases =
      for {chain_name, chain} <- chains,
          alias_name <- Map.get(chain, :url_aliases, [chain_name]),
          do: {Map.get(chain, :chain_id), alias_name}

    with :ok <- validate_alias_values(aliases),
         :ok <- validate_unique_aliases(aliases) do
      validate_decimal_alias_collisions(aliases, chain_ids)
    end
  end

  defp validate_alias_values(aliases) do
    case Enum.find(aliases, fn {_chain_id, alias_name} ->
           not (is_binary(alias_name) and String.trim(alias_name) != "")
         end) do
      nil -> :ok
      {chain_id, alias_name} -> {:error, {:invalid_chain_alias, chain_id, alias_name}}
    end
  end

  defp validate_unique_aliases(aliases) do
    case aliases
         |> Enum.group_by(fn {_chain_id, alias_name} -> alias_name end)
         |> Enum.find(fn {_alias_name, values} -> length(values) > 1 end) do
      nil -> :ok
      {alias_name, _values} -> {:error, {:duplicate_chain_alias, alias_name}}
    end
  end

  defp validate_decimal_alias_collisions(aliases, chain_ids) do
    case Enum.find(aliases, fn {chain_id, alias_name} ->
           case Integer.parse(alias_name) do
             {decimal_id, ""} -> decimal_id != chain_id and MapSet.member?(chain_ids, decimal_id)
             _ -> false
           end
         end) do
      nil ->
        :ok

      {chain_id, alias_name} ->
        {:error, {:chain_alias_collides_with_chain_id, chain_id, alias_name}}
    end
  end
end
