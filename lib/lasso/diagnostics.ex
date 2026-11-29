defmodule Lasso.Diagnostics do
  @moduledoc "Operator-facing snapshots of local runtime health."

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CredentialHealth
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.StaleHedge

  @doc "Reloads configured profiles and synchronously reconciles their runtime."
  @spec reload_profiles() :: :ok | {:error, term()}
  def reload_profiles, do: ConfigStore.reload()

  @doc "Acknowledges local retirement after the operator removes a profile file. Callers must be quiesced."
  @spec retire_tenant(String.t()) :: {:ok, map()} | {:error, term()}
  def retire_tenant(profile) when is_binary(profile) do
    operation = System.unique_integer([:positive, :monotonic])

    with :ok <- reload_profiles(),
         {:error, :not_found} <- ConfigStore.get_profile(profile) do
      receipt = %{
        profile: profile,
        node: node(),
        operation: operation,
        generation: ConfigStore.route_generation(),
        outcome: :ok
      }

      :telemetry.execute([:lasso, :tenant, :retired], %{count: 1}, receipt)
      {:ok, receipt}
    else
      {:ok, _profile} -> {:error, :profile_still_present}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns active managed upstream credential failures across connected nodes."
  @spec credential_health() :: [map()]
  def credential_health, do: CredentialHealth.active()

  @doc "Returns queue occupancy and dropped credential observations on this node."
  @spec credential_health_stats() :: map()
  def credential_health_stats, do: CredentialHealth.stats()

  @doc """
  Stale-route hedges this node dispatched to each upstream of a profile's chain, by
  `{provider_id, transport}`: `window` counts the read families hedged within the current
  evidence lifetime, `total` every hedge dispatched since the node started. Hedges are counted per
  upstream, so a route the profile shares with another profile also counts that profile's.
  """
  @spec hedges(String.t(), pos_integer()) :: {:ok, map()} | {:error, :profile_not_found}
  def hedges(profile, chain_id) do
    case Catalog.get_routing_plan(Catalog.snapshot(), profile, chain_id) do
      {:ok, plan} ->
        counts = StaleHedge.counts(chain_id)

        {:ok,
         for provider <- plan.providers, transport <- provider.transports, into: %{} do
           {{provider.id, transport},
            Map.get(counts, {provider.instance_id, transport}, %{window: 0, total: 0})}
         end}

      _ ->
        {:error, :profile_not_found}
    end
  end

  @doc "Local, body-free learned hints for a configured upstream, grouped by transport."
  @spec provider_knowledge(String.t(), pos_integer(), String.t()) ::
          {:ok, map()} | {:error, atom()}
  def provider_knowledge(profile, chain_id, provider_id) do
    alias Lasso.RPC.{ProviderKnowledge, TransportRegistry}

    with {:ok, plan} <- Catalog.get_routing_plan(Catalog.snapshot(), profile, chain_id),
         provider when not is_nil(provider) <- Enum.find(plan.providers, &(&1.id == provider_id)) do
      hints =
        for transport <- provider.transports,
            subject when not is_nil(subject) <- [
              TransportRegistry.learning_subject_for(
                profile,
                chain_id,
                transport,
                provider.config
              )
            ],
            into: %{} do
          {transport,
           ProviderKnowledge.explain_subject(subject.id, %{profile: profile, chain_id: chain_id})}
        end

      {:ok, hints}
    else
      _ -> {:error, :provider_not_found}
    end
  end
end
