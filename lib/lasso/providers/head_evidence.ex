defmodule Lasso.Providers.HeadEvidence do
  @moduledoc """
  Reads Core's current block-sync facts as a profile-scoped head snapshot.

  This adapter does not publish routing policy. It uses the catalog's active
  profile-to-instance mapping, so another profile's upstream never votes in a
  snapshot, even when both profiles share the same chain ID.
  """

  alias Lasso.BlockSync.Registry
  alias Lasso.Observations.{HeadComparison, HeadSnapshot}
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.RoutingPlan

  @default_block_time_ms 12_000
  @default_freshness_ms 30_000
  @max_freshness_ms 60_000
  @agreement_window_ms 2_000

  # The block time of each chain Lasso ships, read from the shipped profile when Lasso is built,
  # so that profile stays the one place those values are kept.
  @shipped_profile Path.expand("../../../config/profiles/public.yml", __DIR__)
  @external_resource @shipped_profile

  shipped_chains =
    @shipped_profile
    |> File.read!()
    |> String.split(~r/\r?\n---\r?\n/, parts: 2)
    |> List.last()
    |> YamlElixir.read_from_string!()
    |> Map.fetch!("chains")

  @shipped_block_times for {_name, %{"chain_id" => id, "block_time_ms" => ms}} <- shipped_chains,
                           is_integer(ms) and ms > 0,
                           into: %{},
                           do: {id, ms}

  @doc "Captures head evidence for the exact routing-plan generation."
  @spec snapshot_for_plan(RoutingPlan.t()) :: HeadSnapshot.t() | :unavailable
  def snapshot_for_plan(%RoutingPlan{} = plan) do
    generation = plan.generation

    case snapshot(plan.profile, plan.chain_id) do
      {:ok, %HeadSnapshot{revision: ^generation} = snapshot} ->
        snapshot

      _unavailable ->
        :unavailable
    end
  end

  @spec snapshot(String.t(), pos_integer(), integer()) ::
          {:ok, HeadSnapshot.t()} | {:error, :not_found}
  def snapshot(profile_id, chain_id, now_ms \\ System.system_time(:millisecond))
      when is_binary(profile_id) and profile_id != "" and is_integer(chain_id) and
             chain_id > 0 and is_integer(now_ms) do
    with %{generation: generation} = catalog <- Catalog.snapshot(),
         {:ok, scope} <- scope_for(profile_id, chain_id, catalog),
         {:ok, result} <- Registry.get_head_snapshot(scope, generation, now_ms) do
      if Catalog.snapshot() == catalog,
        do: {:ok, result},
        else: {:error, :not_found}
    else
      _missing -> {:error, :not_found}
    end
  end

  @doc "Refresh active profile scopes after one upstream publishes head evidence."
  @spec refresh_for_instance(pos_integer(), String.t()) :: :ok
  def refresh_for_instance(chain_id, instance_id)
      when is_integer(chain_id) and chain_id > 0 and is_binary(instance_id) do
    case Catalog.snapshot() do
      %{generation: generation} = catalog ->
        if Catalog.snapshot() == catalog do
          now_ms = System.system_time(:millisecond)

          catalog
          |> Catalog.get_instance_refs(instance_id)
          |> Enum.uniq()
          |> Enum.each(fn profile_id ->
            with {:ok, scope} <- scope_for(profile_id, chain_id, catalog) do
              Registry.get_head_snapshot(scope, generation, now_ms)
            end
          end)
        end

      _unavailable ->
        :ok
    end

    :ok
  end

  defp scope_for(profile_id, chain_id, catalog) do
    case Catalog.get_routing_plan(catalog, profile_id, chain_id) do
      {:ok, plan} -> {:ok, plan.head_scope}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  The block time head comparison uses for a chain, and where it came from: the profile's
  `block_time_ms` when it sets one, else the value Lasso ships for the chain, else 12 s. Head
  polling reads only the profile's own value.
  """
  @spec block_time_ms(pos_integer(), integer() | nil) ::
          {:configured | :shipped | :default, pos_integer()}
  def block_time_ms(_chain_id, configured) when is_integer(configured) and configured > 0,
    do: {:configured, configured}

  def block_time_ms(chain_id, _configured) do
    case Map.fetch(@shipped_block_times, chain_id) do
      {:ok, shipped} -> {:shipped, shipped}
      :error -> {:default, @default_block_time_ms}
    end
  end

  @doc false
  @spec policy(pos_integer(), integer() | nil) :: HeadComparison.Policy.t()
  def policy(chain_id, configured) do
    {_source, block_time_ms} = block_time_ms(chain_id, configured)

    %HeadComparison.Policy{
      block_time_ms: block_time_ms,
      reference_freshness_ms:
        max(@default_freshness_ms, min(block_time_ms * 4, @max_freshness_ms)),
      agreement_window_ms: @agreement_window_ms
    }
  end
end
