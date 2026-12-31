defmodule Lasso.Test.Harness.Tenant do
  @moduledoc "File-backed adapter for an owned harness profile."
  import ExUnit.Assertions
  alias Lasso.Test.Differential.Recorder
  alias Lasso.Test.Harness.{Rpc, Settle}

  @doc """
  Publishes an owned file profile for `providers`. A `nil` field in `opts[:providers]` leaves
  that field out of the provider entry, as if the operator never wrote it. The chain is 31337
  unless `opts[:chain]` sets another `chain_id`, which the upstreams must then answer.
  """
  def open!(providers, opts \\ []) do
    slug = "harness-#{Lasso.Test.Harness.Unique.integer()}"
    Recorder.profile(slug)
    file = Path.join(System.fetch_env!("LASSO_PROFILES_DIR"), slug <> ".yml")

    config = configuration(providers, opts)
    chain_id = get_in(config, ["chains", "anvil", "chain_id"])

    File.write!(
      file,
      "---\nname: Harness\nslug: #{slug}\n---\n" <> Jason.encode!(config)
    )

    try do
      assert :ok = Lasso.Diagnostics.reload_profiles()
      {:ok, {_address, port}} = LassoWeb.Endpoint.server_info(:http)
      origin = "http://127.0.0.1:#{port}"

      tenant = %{
        file: file,
        profile: slug,
        chain_id: chain_id,
        rpc_url: "#{origin}/rpc/profile/#{slug}/priority/#{chain_id}",
        soon_probes: soon_probes()
      }

      Settle.await("Core ready", fn ->
        case Finch.build(:get, "#{origin}/api/ready") |> Finch.request(Lasso.Finch) do
          {:ok, %{status: 200}} -> {:ok, :ready}
          other -> other
        end
      end)

      chain_hex = "0x" <> String.downcase(Integer.to_string(chain_id, 16))

      Settle.await("Core tenant credential HTTP route", fn ->
        case Rpc.call(tenant, "eth_chainId") do
          %{body: %{"result" => ^chain_hex}} -> {:ok, :routed}
          other -> other
        end
      end)

      tenant
    rescue
      error ->
        File.rm!(file)
        assert {:ok, _} = Lasso.Diagnostics.retire_tenant(slug)
        reraise error, __STACKTRACE__
    end
  end

  @doc "Publishes an owned file-profile replacement and joins its reload."
  def replace!(tenant, providers, opts \\ []) do
    write_replacement!(tenant, providers, opts)
    assert :ok = Lasso.Diagnostics.reload_profiles()
    tenant
  end

  @doc """
  Rejects an invalid owned file replacement while its live configuration keeps serving, and
  returns the reload's error reason.
  """
  def reject_replace!(tenant, providers, opts) do
    write_replacement!(tenant, providers, opts)
    assert {:error, reason} = Lasso.Diagnostics.reload_profiles()
    reason
  end

  @doc "Returns the owned provider's operator knowledge report in the shared report shape."
  def knowledge!(tenant, fleet) do
    {:ok, hints} =
      Lasso.Diagnostics.provider_knowledge(tenant.profile, tenant.chain_id, fleet.name)

    for hint <- Map.get(hints, :http, []) do
      %{
        "kind" => to_string(hint.kind),
        "source" => if(hint.source == :local, do: "learned", else: to_string(hint.source)),
        "value" => Map.get(hint, :value),
        "transport" => "http"
      }
    end
  end

  defp write_replacement!(tenant, providers, opts) do
    [metadata, _document] = tenant.file |> File.read!() |> String.split("\n---\n", parts: 2)

    File.write!(
      tenant.file,
      metadata <> "\n---\n" <> Jason.encode!(configuration(providers, opts))
    )
  end

  defp configuration(providers, opts) do
    overrides = Keyword.get(opts, :providers, %{})

    config = %{
      "chains" => %{
        "anvil" => %{
          "chain_id" => 31_337,
          "head_policy" => "off",
          "providers" =>
            Enum.with_index(providers, 1)
            |> Enum.map(fn {fleet, priority} ->
              fields = Map.get(overrides, fleet.name, %{})
              limits = Map.get(fields, "limits", %{})

              capabilities =
                Map.get(fields, "capabilities", %{})
                |> declare_span(limits["logs_span"])
                |> declare_methods(limits["methods_blocked"])

              %{
                "priority" => priority,
                "subscribe_new_heads" => false,
                "background_observations" => false
              }
              |> Map.merge(Map.drop(fields, ["heads", "limits", "capabilities"]))
              |> Map.merge(%{
                "id" => fleet.name,
                "name" => fleet.name,
                "url" => fleet.url,
                "capabilities" => capabilities
              })
              |> Map.reject(fn {_field, value} -> is_nil(value) end)
            end)
        }
      }
    }

    update_in(config, ["chains", "anvil"], &Map.merge(&1, Keyword.get(opts, :chain, %{})))
  end

  defp declare_span(capabilities, nil), do: capabilities

  defp declare_span(capabilities, span),
    do:
      Map.update(
        capabilities,
        "limits",
        %{"max_block_range" => span},
        &Map.put(&1, "max_block_range", span)
      )

  defp declare_methods(capabilities, nil), do: capabilities

  defp declare_methods(capabilities, methods),
    do: Map.put(capabilities, "unsupported_methods", methods)

  @doc "Serving owners whose identities must survive an injected fault in this adapter."
  def serving_owners do
    Map.new(
      [LassoWeb.Endpoint, Lasso.Providers.Catalog.Owner, Lasso.Config.ConfigStore],
      &{&1, Process.whereis(&1)}
    )
  end

  def credentials(t), do: %{rpc_url: t.rpc_url}

  def close!(t) do
    await_soon_probes(t)
    marker = Settle.listen([:lasso, :tenant, :retired])

    try do
      File.rm!(t.file)
      assert {:ok, receipt} = Lasso.Diagnostics.retire_tenant(t.profile)

      Settle.event(
        marker,
        &(&1.profile == t.profile and &1.node == node() and &1.generation == receipt.generation and
            &1.operation == receipt.operation and &1.outcome == :ok)
      )

      :ok
    after
      Settle.unlisten(marker)
    end
  end

  @doc """
  Waits for the upstream's WebSocket and opens its channels, so no background opener races a
  request to decide which configuration a channel carries.
  """
  def connected!(tenant, fleet, tries \\ 100) do
    instance =
      Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, tenant.chain_id, fleet.name)

    connected? =
      is_pid(
        GenServer.whereis(Lasso.RPC.Transport.WebSocket.Connection.via_instance_name(instance))
      ) and
        Lasso.RPC.Transport.WebSocket.Connection.status(instance).connected

    cond do
      connected? ->
        for transport <- [:http, :ws] do
          {:ok, _channel} =
            Lasso.RPC.TransportRegistry.get_channel(
              tenant.profile,
              tenant.chain_id,
              fleet.name,
              transport
            )
        end

        :ok

      tries > 0 ->
        Process.sleep(20)
        connected!(tenant, fleet, tries - 1)

      true ->
        raise "no connected WebSocket for #{fleet.name}"
    end
  end

  defp soon_probes,
    do: if(Recorder.attached?(), do: Recorder.soon_probes(), else: 0)

  # A failed attempt asks for its upstream to be probed at the coordinator's next tick, 200 ms
  # away at most. Under the trace differential the tenant stays open until that probe has been
  # sent, so whether it lands does not depend on how soon the test finishes.
  defp await_soon_probes(%{soon_probes: before}) do
    if soon_probes() > before, do: Process.sleep(500)
  end

  defp await_soon_probes(_tenant), do: :ok
end
