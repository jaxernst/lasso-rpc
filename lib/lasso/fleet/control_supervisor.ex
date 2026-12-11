defmodule Lasso.Fleet.ControlSupervisor do
  @moduledoc false
  use GenServer

  @spec child_spec({atom(), [Supervisor.child_spec() | module() | {module(), term()}]}) ::
          Supervisor.child_spec()
  def child_spec({name, _} = opts) do
    %{id: name, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @spec available?() :: boolean()
  def available? do
    Process.whereis(Lasso.Config.ConfigStore) != nil and
      Process.whereis(Lasso.Providers.Catalog.Owner) != nil
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    case start_subtree(opts) do
      {:ok, pid} -> {:ok, {opts, pid, now(), 0}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, _}, {opts, pid, started, failures}) do
    failures = if now() - started >= 5_000, do: 0, else: failures
    {:noreply, schedule(opts, failures)}
  end

  def handle_info(:restart, {opts, nil, _, failures}) do
    case start_subtree(opts) do
      {:ok, pid} -> {:noreply, {opts, pid, now(), failures}}
      {:error, _} -> {:noreply, schedule(opts, failures)}
    end
  end

  @impl true
  def terminate(_, {_, pid, _, _}) do
    if pid && Process.alive?(pid), do: Supervisor.stop(pid)
    :ok
  end

  defp start_subtree({name, children}),
    do: Supervisor.start_link(children, name: name, strategy: :one_for_one)

  defp schedule({name, _} = opts, failures) do
    delay = min(1_000 * Integer.pow(2, min(failures, 5)), 30_000)

    :telemetry.execute([:lasso, :fleet, :configuration_unavailable], %{retry_ms: delay}, %{
      subtree: name
    })

    Process.send_after(self(), :restart, delay)
    {opts, nil, now(), failures + 1}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
