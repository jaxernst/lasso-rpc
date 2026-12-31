defmodule Lasso.Providers.ProbeTelemetry do
  @moduledoc """
  Reports each identity probe that was sent.

  Emits `[:lasso, :provider, :health_probe, :stop]` once for each probe whose
  request the HTTP client confirmed writing to the upstream. A probe that was
  skipped, deferred, refused locally or never connected emits nothing.

  Measurements carry `duration` in native time units. Metadata carries
  `chain_id`, `instance_id`, `transport`, `method`, `profiles` (every profile
  that referenced the instance when the probe started), `node_id`,
  `observed_at_ms`, `outcome` and `error_category`. `outcome` is `:success`,
  `:rate_limited`, `:auth_failed` or `:failure`. `error_category` is `nil` on
  success and otherwise `:rate_limit`, `:auth_error`, `:timeout`,
  `:network_error`, `:server_error`, `:client_error`, `:invalid_result` for a
  JSON-RPC error or an answer that does not name the configured chain, or
  `:other`. No provider text, URL or credential is included.

  The event is emitted from the probe's own task after its health and identity
  writes, so a slow handler delays only that probe's result.
  """

  alias Lasso.Cluster.Topology
  alias Lasso.Core.Transport.AttemptProtocol
  alias Lasso.Providers.Catalog

  @type probe :: %{
          instance_id: String.t(),
          chain_id: pos_integer(),
          profiles: [String.t()],
          dispatch: AttemptProtocol.context(),
          started_at: integer()
        }

  @doc "Starts tracking a probe; its `dispatch` goes to the HTTP client with the request."
  @spec start(String.t(), pos_integer(), pos_integer()) :: probe()
  def start(instance_id, chain_id, timeout_ms) do
    deadline_us = System.monotonic_time(:microsecond) + timeout_ms * 1_000

    %{
      instance_id: instance_id,
      chain_id: chain_id,
      profiles: instance_id |> Catalog.get_instance_refs() |> Enum.sort(),
      dispatch: AttemptProtocol.new_context(self(), make_ref(), deadline_us),
      started_at: System.monotonic_time()
    }
  end

  @doc "Emits the probe's event if its request was sent."
  @spec stop(probe(), term()) :: :ok
  def stop(probe, result) do
    if AttemptProtocol.dispatch_state(probe.dispatch) == :confirmed do
      {outcome, error_category} = classify(result)

      :telemetry.execute(
        [:lasso, :provider, :health_probe, :stop],
        %{duration: System.monotonic_time() - probe.started_at},
        %{
          chain_id: probe.chain_id,
          instance_id: probe.instance_id,
          transport: :http,
          method: "eth_chainId",
          profiles: probe.profiles,
          node_id: Topology.self_node_id(),
          observed_at_ms: System.system_time(:millisecond),
          outcome: outcome,
          error_category: error_category
        }
      )
    end

    :ok
  end

  defp classify(:success), do: {:success, nil}
  defp classify({:rate_limited, _reason}), do: {:rate_limited, :rate_limit}
  defp classify({:auth_failed, _status}), do: {:auth_failed, :auth_error}
  defp classify({:failure, reason}), do: {:failure, error_category(reason)}

  defp error_category(%Finch.TransportError{reason: :timeout}), do: :timeout
  defp error_category(%Finch.TransportError{}), do: :network_error
  defp error_category({:json_rpc_error, _reason}), do: :invalid_result
  defp error_category({:http_status, status}) when status >= 500, do: :server_error
  defp error_category({:http_status, _status}), do: :client_error
  defp error_category(_reason), do: :other
end
