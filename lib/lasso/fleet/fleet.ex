defmodule Lasso.Fleet do
  @moduledoc """
  Validates loaded profile documents and derives the immutable routing fleet.
  The builder uses no processes, clock, logging, or mutable application state.
  Budget counters and publication generations are attached by the Publisher.
  """

  alias Lasso.Config.{ChainConfig, ConfigValidator, FileSchema, ObservationConfig}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Fleet.{Instance, Socket}
  alias Lasso.Providers.{HeadEvidence, InstanceId, ProviderHeaders}
  alias Lasso.RPC.{BoundedIdentifier, RoutingPlan}
  alias Lasso.RPC.Providers.Capabilities

  @max_scope_bytes BoundedIdentifier.max_bytes()

  defstruct [:documents, :profiles, :rows, :budgets, :head_scopes, warnings: []]

  @type t :: %__MODULE__{}
  @spec build(term()) :: {:ok, t()} | {:error, term()}
  @doc "Validates profile documents and builds a fleet."
  def build(documents) when is_list(documents), do: build(%{documents: documents})

  def build(%{documents: documents} = input) when is_list(documents) do
    with :ok <- validate_unique_profile_ids(documents),
         :ok <- validate_documents(documents, Map.get(input, :global_publication?, false)),
         :ok <- validate_unique_profile_slugs(documents) do
      profiles =
        Map.new(documents, fn spec ->
          {spec.profile_id, Map.new(spec.chains, fn {_, chain} -> {chain.chain_id, chain} end)}
        end)

      {:ok, derive(documents, profiles)}
    end
  rescue
    error -> {:error, {error.__struct__, Exception.message(error)}}
  end

  def build(_input), do: {:error, :invalid_profile_specs}

  @doc "Runs the checks that span documents: unique profile IDs and unique scoped slugs."
  @spec validate_identities([term()]) :: :ok | {:error, term()}
  def validate_identities(documents) do
    if Enum.all?(documents, &is_map/1) do
      with :ok <- validate_unique_profile_ids(documents),
           do: validate_unique_profile_slugs(documents)
    else
      {:error, :invalid_profile_specs}
    end
  end

  defp validate_documents(documents, global_publication?) do
    Enum.reduce_while(documents, :ok, fn spec, :ok ->
      case validate_profile_spec(spec, global_publication?) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp derive(documents, profiles) do
    hung_last = Map.new(documents, &{&1.profile_id, Map.get(&1, :try_hung_providers_last, false)})

    rows =
      Enum.reduce(profiles, %{}, fn {profile, chains}, rows ->
        Enum.reduce(chains, rows, fn {chain_id, chain}, rows ->
          build_chain(rows, profile, chain_id, chain, hung_last[profile])
        end)
      end)

    {collisions, rows} = Map.pop(rows, :warnings, [])
    rows = put_ws_sockets(rows, profiles)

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
        warning <- [config_warning(chain.providers), block_time_warning(chain_id, chain)],
        warning,
        do: Map.merge(warning, %{profile: profile, chain: chain_id})
  end

  defp config_warning(providers) do
    case chain_warning(providers) do
      nil -> nil
      reason -> %{kind: :chain_config, reason: reason}
    end
  end

  # Head comparison assumes 12 s blocks for a chain that sets no block time and that Lasso
  # ships no block time for. A chain with one upstream has no heads to compare.
  defp block_time_warning(_chain_id, %{providers: providers}) when length(providers) < 2,
    do: nil

  defp block_time_warning(chain_id, chain) do
    case HeadEvidence.block_time_ms(chain_id, chain.block_time_ms) do
      {:default, _block_time_ms} -> %{kind: :block_time_unset}
      _known -> nil
    end
  end

  defp chain_warning([]), do: :no_providers

  defp chain_warning(providers) do
    if Enum.any?(providers, &(is_nil(&1.id) or is_nil(&1.name) or is_nil(&1.url))),
      do: :invalid_provider
  end

  defp budgets(profiles) do
    for {_profile, chains} <- profiles,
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
            raise ArgumentError, "conflicting request_budget for upstream #{identity}"

          :error ->
            Map.put(acc, identity, config)
        end
    end
  end

  defp build_chain(rows, profile, chain_id, chain, hung_last) do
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
    |> Map.put({:routing_plan, profile, chain_id}, %{plan | try_hung_providers_last: hung_last})
    |> Map.update({:chain_instances, chain_id}, Enum.uniq(instances), &Enum.uniq(&1 ++ instances))
  end

  defp put_instance(rows, instance_id, profile, chain_id, chain, provider) do
    key = {:instance, instance_id}

    case Map.fetch(rows, key) do
      :error ->
        Map.put(rows, key, instance_config(profile, chain_id, chain, provider))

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

  defp instance_config(profile, chain_id, chain_config, provider) do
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
      ws_socket_id: ws_socket_id(profile, chain_id, provider),
      canonical_config: %{
        id: provider.id,
        name: provider.name,
        url: provider.url,
        ws_url: provider.ws_url
      }
    })
    |> then(&struct!(Instance, &1))
  end

  defp ws_socket_id(_profile, _chain_id, %{ws_url: nil}), do: nil

  defp ws_socket_id(profile, chain_id, provider),
    do:
      InstanceId.socket_id(chain_id, provider,
        profile_id: profile,
        sharing_mode: provider.sharing_mode
      )

  # A socket serves every profile attached through its instances, so it detects stale
  # newHeads at the earliest deadline any of those profiles requires.
  defp put_ws_sockets(rows, profiles) do
    attachments =
      for {{:instance, id}, %{ws_socket_id: socket} = instance} <- rows,
          is_binary(socket),
          do: {socket, id, instance}

    attachments
    |> Enum.sort()
    |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
    |> Enum.reduce(rows, fn {socket, [{_, owner} | _] = attached}, rows ->
      instances = Enum.map(attached, &elem(&1, 0))

      timeout =
        Enum.min(
          for id <- instances,
              profile <- Map.fetch!(rows, {:instance_refs, id}),
              do: profiles[profile][owner.chain_id].websocket.new_heads_timeout_ms
        )

      Map.put(rows, {:ws_socket, socket}, %Socket{
        chain_id: owner.chain_id,
        name: owner.name,
        ws_url: owner.ws_url,
        headers: owner.headers,
        instances: instances,
        new_heads_timeout_ms: timeout
      })
    end)
  end

  @doc """
  Returns each physical WebSocket's attached logical instances, keyed by socket ID.

  Logical instances that share a chain, normalized WS URL, credentials and isolation
  boundary attach to one socket; see `Lasso.Providers.InstanceId.socket_id/3`.
  """
  @spec physical_sockets(t()) :: %{String.t() => [String.t()]}
  def physical_sockets(%__MODULE__{rows: rows}),
    do: for({{:ws_socket, id}, socket} <- rows, into: %{}, do: {id, socket.instances})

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
        HeadEvidence.policy(chain_id, chain_config.block_time_ms)
      )

    %RoutingPlan{
      profile: profile,
      chain_id: chain_id,
      generation: 0,
      providers: providers,
      routing: chain_config.routing,
      verify_logs: Map.get(chain_config, :verify_logs, "off"),
      retry_null_latest: Map.get(chain_config, :retry_null_latest, false),
      verify_logs_sample: Map.get(chain_config, :verify_logs_sample, 1),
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

  defp validate_unique_profile_slugs(documents) do
    keys = for %{scope: scope, slug: slug} <- documents, do: {scope, slug}

    if length(keys) == MapSet.size(MapSet.new(keys)),
      do: :ok,
      else: {:error, :duplicate_profile_slug}
  end

  @doc false
  @spec validate_profile_spec(term(), boolean()) :: :ok | {:error, term()}
  def validate_profile_spec(
        %{
          scope: scope,
          profile_id: profile_id,
          slug: slug,
          chains: chains
        } = spec,
        global_publication?
      )
      when (scope == :system or
              (is_binary(scope) and byte_size(scope) in 1..@max_scope_bytes)) and
             is_binary(profile_id) and is_binary(slug) and is_map(chains) do
    ids = Enum.map(chains, fn {_name, chain} -> Map.get(chain, :chain_id) end)

    cond do
      not Enum.all?(ids, &(is_integer(&1) and &1 > 0)) ->
        {:error, :invalid_chain_id}

      not is_boolean(Map.get(spec, :try_hung_providers_last, false)) ->
        {:error, :invalid_try_hung_providers_last}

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

      Enum.any?(chains, fn {_, chain} -> not ChainConfig.valid_log_check?(chain) end) ->
        {:error, :invalid_verify_logs}

      not Enum.all?(chains, fn {_, chain} ->
        FileSchema.timeouts?(Map.get(chain, :timeouts, %{}))
      end) ->
        {:error, :invalid_timeouts}

      Enum.any?(chains, fn {_, chain} ->
        Map.get(chain, :strategy) not in [nil | Map.values(ChainConfig.strategies())]
      end) ->
        {:error, :invalid_strategy}

      Enum.any?(chains, fn {_, chain} -> Map.get(chain, :head_policy) == "global" end) and
          not global_publication? ->
        {:error, :global_publication_unconfigured}

      true ->
        with :ok <- validate_chain_aliases(chains, MapSet.new(ids)),
             :ok <- validate_profile_allow_lists(chains),
             :ok <- validate_profile_routing(chains),
             :ok <- validate_profile_provider_placeholders(chains),
             :ok <- validate_profile_provider_urls(chains),
             :ok <- validate_profile_provider_headers(chains) do
          case spec do
            %{name: name} when is_binary(name) -> :ok
            _ -> {:error, :invalid_profile_spec}
          end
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

  defp validate_profile_provider_urls(chains) do
    endpoints =
      for {chain_name, chain} <- chains,
          provider <- chain.providers,
          url <- [provider.url, provider.ws_url],
          not is_nil(url),
          do: {chain_name, provider.id, url}

    Enum.reduce_while(endpoints, :ok, fn {chain, provider, url}, :ok ->
      case ConfigValidator.validate_provider_url(url) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_provider_url, chain, provider, reason}}}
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

  # A list under a string key is ignored and `["*"]` allows everything, so either would leave
  # its provider unrestricted. Routes match methods against these lists, so this runs first.
  defp validate_profile_allow_lists(chains) do
    Enum.reduce_while(chains, :ok, fn {chain_name, chain}, :ok ->
      case Enum.find(chain.providers, &(not allow_list?(&1.capabilities))) do
        nil -> {:cont, :ok}
        provider -> {:halt, {:error, {:invalid_supported_methods, chain_name, provider.id}}}
      end
    end)
  end

  defp allow_list?(%{"supported_methods" => _}), do: false
  defp allow_list?(%{supported_methods: methods}), do: Capabilities.allow_list?(methods)
  defp allow_list?(_capabilities), do: true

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
