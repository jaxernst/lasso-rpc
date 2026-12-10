defmodule Lasso.Application do
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args), do: Lasso.Supervisor.start_link([])

  @impl true
  def prep_stop(state) do
    if Process.whereis(Lasso.BlockPublication.Runtime) do
      case Lasso.BlockPublication.Runtime.quiesce() do
        :ok -> :ok
        {:error, _} -> warn_unfenced_shutdown()
      end
    end

    state
  catch
    :exit, _ ->
      warn_unfenced_shutdown()
      state
  end

  defp warn_unfenced_shutdown do
    Logger.warning(
      "Block publication shutdown could not record every boot fence; replacement requires recovery"
    )
  end

  @doc false
  defdelegate http_pool_options(), to: Lasso.Supervisor
end
