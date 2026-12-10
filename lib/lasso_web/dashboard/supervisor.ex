defmodule LassoWeb.Dashboard.Supervisor do
  @moduledoc false

  use Supervisor

  @spec start_link([]) :: Supervisor.on_start()
  def start_link([]), do: Supervisor.start_link(__MODULE__, [])

  @impl true
  def init([]) do
    children = [
      LassoWeb.Dashboard.TrafficCounters,
      Lasso.VMMetricsCollector,
      {Registry, keys: :unique, name: Lasso.Dashboard.StreamRegistry},
      {DynamicSupervisor, name: Lasso.Dashboard.StreamSupervisor, strategy: :one_for_one},
      LassoWeb.Dashboard.MetricsStore
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
