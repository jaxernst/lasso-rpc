defmodule Lasso.Core.Support.DynamicSupervisorCall do
  @moduledoc """
  Converts exits from DynamicSupervisor calls into typed errors.

  Dynamic supervisors may be restarting while configuration reconciliation is
  adding or removing children. Callers retain ownership of retry and logging
  policy; this module only keeps an unavailable supervisor from terminating the
  reconciliation owner.
  """

  @type supervisor :: Supervisor.supervisor()
  @type child_spec ::
          Supervisor.child_spec()
          | {module(), term()}
          | module()
          | :supervisor.child_spec()
  @type call_error :: {:supervisor_exit, term()}
  @call_timeout_ms 2_000

  @doc "Lists running children with a bound suitable for reconciliation."
  @spec children(supervisor(), timeout()) :: {:ok, [tuple()]} | {:error, call_error()}
  def children(supervisor, timeout \\ @call_timeout_ms) do
    {:ok, GenServer.call(supervisor, :which_children, timeout)}
  catch
    :exit, reason -> {:error, {:supervisor_exit, reason}}
  end

  @spec start_child(supervisor(), child_spec()) ::
          DynamicSupervisor.on_start_child() | {:error, call_error()}
  def start_child(supervisor, child_spec) do
    bounded_call(fn -> DynamicSupervisor.start_child(supervisor, child_spec) end)
  end

  @spec child_current?(Supervisor.supervisor(), pid()) :: boolean()
  def child_current?(supervisor, child) do
    with pid when is_pid(pid) <- GenServer.whereis(supervisor),
         {:links, links} <- Process.info(child, :links) do
      pid in links
    else
      _ -> false
    end
  end

  @spec terminate_child(supervisor(), pid(), timeout()) :: :ok | {:error, term()}
  def terminate_child(supervisor, pid, timeout \\ @call_timeout_ms) when is_pid(pid) do
    bounded_call(fn -> DynamicSupervisor.terminate_child(supervisor, pid) end, timeout)
  end

  defp bounded_call(operation, timeout \\ @call_timeout_ms) do
    caller = self()
    token = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            operation.()
          catch
            :exit, reason -> {:error, {:supervisor_exit, reason}}
          end

        send(caller, {token, result})
      end)

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:supervisor_exit, reason}}
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        Process.exit(pid, :kill)

        receive do
          {^token, _late_result} -> :ok
        after
          0 -> :ok
        end

        {:error, {:supervisor_exit, :timeout}}
    end
  end
end
