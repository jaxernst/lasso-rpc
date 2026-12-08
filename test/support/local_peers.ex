defmodule Lasso.Test.LocalPeers do
  @moduledoc """
  Starts BEAM peers running `:lasso` for one test and removes them before the next test starts.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @disconnect_timeout_ms 30_000

  @spec start(pos_integer(), String.t(), keyword()) :: [node()]
  def start(count, prefix, lasso_env \\ []) do
    {_output, 0} = System.cmd("epmd", ["-daemon"])
    :ok = LocalCluster.start()

    endpoint =
      :lasso
      |> Application.get_env(LassoWeb.Endpoint)
      |> Keyword.put(:server, false)
      |> Keyword.put(:http, ip: {127, 0, 0, 1}, port: 0)

    {:ok, cluster} =
      LocalCluster.start_link(count,
        prefix: "#{prefix}#{System.unique_integer([:positive])}",
        applications: [:lasso],
        environment: [lasso: [{LassoWeb.Endpoint, endpoint} | lasso_env]]
      )

    {:ok, nodes} = LocalCluster.nodes(cluster)
    on_exit(fn -> stop(cluster, nodes) end)
    nodes
  end

  # Peers halt asynchronously after the cluster process exits, so wait for each
  # nodedown before the next test can observe the topology.
  defp stop(cluster, nodes) do
    :ok = :net_kernel.monitor_nodes(true)
    if Process.alive?(cluster), do: GenServer.stop(cluster, :normal, @disconnect_timeout_ms)

    for node <- nodes, node in Node.list() do
      receive do
        {:nodedown, ^node} -> :ok
      after
        @disconnect_timeout_ms -> raise "peer #{node} did not disconnect"
      end
    end

    :ok
  end
end
