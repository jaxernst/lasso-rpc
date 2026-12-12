defmodule Lasso.Core.Transport.HTTP.Dial.Pool do
  @moduledoc """
  Owns the Finch pool of one dialed address, which lives exactly as long as this process.

  The process stops after `max_idle_time` without a send, once no request holds a connection,
  or when its Finch instance goes down. Sends find it in a registry and stamp their time there
  without messaging it.
  """

  use GenServer, restart: :temporary

  @typep args :: %{
           finch_name: Finch.name(),
           pool: Finch.Pool.t(),
           options: keyword(),
           max_idle_time: pos_integer(),
           sender: pid()
         }

  @doc "Stamps a send on the address's pool. False when there is no pool to send on."
  @spec use_running(atom(), Finch.name(), Finch.Pool.t()) :: boolean()
  def use_running(registry, finch_name, pool) do
    with [{_owner, last_used}] <- Registry.lookup(registry, {finch_name, pool}),
         {:ok, _worker} <- Finch.find_pool(finch_name, pool) do
      :atomics.put(last_used, 1, now())
      true
    else
      _not_running -> false
    end
  end

  @doc false
  @spec start_link({atom(), args()}) :: GenServer.on_start()
  def start_link({registry, %{finch_name: finch_name, pool: pool} = args}) do
    last_used = :atomics.new(1, [])
    :atomics.put(last_used, 1, now())
    name = {:via, Registry, {registry, {finch_name, pool}, last_used}}

    GenServer.start_link(__MODULE__, Map.put(args, :last_used, last_used), name: name)
  end

  @impl true
  def init(%{sender: sender, finch_name: finch_name, pool: pool, options: options} = args) do
    # A sender killed at its deadline while this start was queued needs no pool.
    if Process.alive?(sender) do
      child = {Finch.Pool, [finch: finch_name, pool: pool] ++ options}
      {:ok, supervisor} = Supervisor.start_link([child], strategy: :one_for_one)
      # A restarted Finch instance has no record of this pool, so it could not be sent on.
      Process.monitor(finch_name)
      check_after(args.max_idle_time)

      {:ok,
       args
       |> Map.take([:finch_name, :pool, :max_idle_time, :last_used])
       |> Map.put(:supervisor, supervisor)}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:check, state) do
    idle_time = now() - :atomics.get(state.last_used, 1)

    cond do
      idle_time < state.max_idle_time ->
        check_after(state.max_idle_time - idle_time)
        {:noreply, state}

      in_use?(state) ->
        check_after(state.max_idle_time)
        {:noreply, state}

      true ->
        retire(state)
    end
  end

  def handle_info({:DOWN, _monitor, :process, _finch, _reason}, state), do: retire(state)

  # Stopped before this process exits, so the next send can start the same pool.
  defp retire(state) do
    :ok = Supervisor.stop(state.supervisor)
    {:stop, :normal, state}
  end

  defp in_use?(%{finch_name: finch_name, pool: pool}) do
    case Finch.get_pool_status(finch_name, pool) do
      {:ok, workers} -> Enum.any?(workers, &(&1.in_use_connections > 0))
      {:error, :not_found} -> false
    end
  end

  defp check_after(milliseconds), do: Process.send_after(self(), :check, milliseconds)

  defp now, do: System.monotonic_time(:millisecond)
end
