defmodule Lasso.RPC.SplitWindow do
  @moduledoc """
  The places split `eth_getLogs` reads share on one provider of one chain: four pieces in
  flight, whichever reads they belong to, given first come, first served.

  A piece enters before its send and leaves once the send returns. A piece that finds every
  place taken waits until the time it gives, then goes without a place: running out while
  waiting is the piece's own time-out. The window monitors each holder and waiter, so a
  piece whose process ends frees its place or its turn. A waiting piece monitors the window in
  turn: when the window is gone, every caller goes on without a place (`{:ok, nil}`), so the
  limit lapses until it restarts but no read is lost.

  The window also holds the sends each read took from request budgets when it planned. It
  monitors the read's process, so the sends its pieces never spent go back to their budgets
  when the read settles or its process ends, however it ends.
  """

  use GenServer

  alias Lasso.Core.Transport.UpstreamAdmission

  @places 4

  @type key :: {term(), String.t()}
  @type taken :: [{UpstreamAdmission.budget(), pos_integer()}]
  @type credit :: %{String.t() => :atomics.atomics_ref()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The places each provider of a chain has."
  @spec places() :: pos_integer()
  def places, do: @places

  @doc """
  Takes a place on `key` for the calling process, waiting at most until `until_us`, a monotonic
  microsecond time. Returns the place to give back with `leave/1`, or `:timeout`.
  """
  @spec enter(key(), integer(), GenServer.server()) :: {:ok, reference() | nil} | :timeout
  def enter(key, until_us, window \\ __MODULE__) do
    place = make_ref()

    case call(window, {:enter, key, place, self()}) do
      :entered -> {:ok, place}
      :queued -> await(place, until_us, window)
      :gone -> {:ok, nil}
    end
  end

  @doc "Takes a free place on `key` for the calling process without waiting, or answers `:full`."
  @spec try_enter(key(), GenServer.server()) :: {:ok, reference() | nil} | :full
  def try_enter(key, window \\ __MODULE__) do
    place = make_ref()

    case call(window, {:try, key, place, self()}) do
      :entered -> {:ok, place}
      :full -> :full
      :gone -> {:ok, nil}
    end
  end

  @doc "Gives a place back; the oldest waiter on its key takes it."
  @spec leave(reference() | nil, GenServer.server()) :: :ok
  def leave(place, window \\ __MODULE__)
  def leave(nil, _window), do: :ok
  def leave(place, window), do: GenServer.cast(window, {:leave, place})

  @doc """
  Holds the sends the calling read took and the credit its pieces spend them from, until
  `settle/4` or the read's process ends. Returns the charge to settle, or nil.
  """
  @spec charge(taken(), credit() | nil, GenServer.server()) :: reference() | nil
  def charge(taken, credit, window \\ __MODULE__)
  def charge([], _credit, _window), do: nil

  def charge(taken, credit, window) do
    case call(window, {:charge, self(), taken, credit}) do
      :gone -> nil
      charge -> charge
    end
  end

  @doc """
  Gives back the sends of a read's charge its pieces never spent. A charge the window no longer
  holds, after a restart, is settled here instead.
  """
  @spec settle(reference() | nil, taken(), credit() | nil, GenServer.server()) :: :ok
  def settle(charge, taken, credit, window \\ __MODULE__)
  def settle(_charge, [], _credit, _window), do: :ok

  def settle(charge, taken, credit, window) do
    case charge && call(window, {:settle, charge}) do
      :ok -> :ok
      _unheld -> give_back(taken, credit)
    end
  end

  @doc "How many places are taken and how many pieces wait, per key."
  @spec stats(GenServer.server()) :: %{key() => {non_neg_integer(), non_neg_integer()}}
  def stats(window \\ __MODULE__), do: GenServer.call(window, :stats)

  defp await(place, until_us, window) do
    wait_ms = max(div(until_us - System.monotonic_time(:microsecond), 1_000), 0)
    monitor = Process.monitor(GenServer.whereis(window) || window)

    result =
      receive do
        {__MODULE__, ^place} -> {:ok, place}
        {:DOWN, ^monitor, :process, _pid, _reason} -> {:ok, nil}
      after
        wait_ms -> withdraw(place, window)
      end

    Process.demonitor(monitor, [:flush])
    result
  end

  defp withdraw(place, window) do
    case call(window, {:withdraw, place}) do
      :withdrawn ->
        :timeout

      :gone ->
        {:ok, nil}

      :entered ->
        receive do
          {__MODULE__, ^place} -> :ok
        end

        leave(place, window)
        :timeout
    end
  end

  defp call(window, request) do
    GenServer.call(window, request)
  catch
    :exit, _reason -> :gone
  end

  @impl true
  def init(:ok), do: {:ok, %{keys: %{}, places: %{}, charges: %{}}}

  @impl true
  def handle_call({:enter, key, place, pid}, _from, state) do
    %{held: held, queue: queue} = Map.get(state.keys, key, %{held: 0, queue: :queue.new()})
    entry = %{key: key, pid: pid, monitor: Process.monitor(pid), held?: held < @places}
    state = put_in(state.places[place], entry)

    if entry.held? do
      {:reply, :entered, put_key(state, key, held + 1, queue)}
    else
      {:reply, :queued, put_key(state, key, held, :queue.in(place, queue))}
    end
  end

  def handle_call({:try, key, place, pid}, from, state) do
    case Map.get(state.keys, key, %{held: 0}) do
      %{held: held} when held < @places -> handle_call({:enter, key, place, pid}, from, state)
      _full -> {:reply, :full, state}
    end
  end

  def handle_call({:withdraw, place}, _from, state) do
    case Map.fetch(state.places, place) do
      {:ok, %{held?: true}} -> {:reply, :entered, state}
      {:ok, _waiting} -> {:reply, :withdrawn, forget(state, place)}
      :error -> {:reply, :withdrawn, state}
    end
  end

  def handle_call({:charge, pid, taken, credit}, _from, state) do
    charge = Process.monitor(pid)
    {:reply, charge, put_in(state.charges[charge], {taken, credit})}
  end

  def handle_call({:settle, charge}, _from, state) do
    case Map.pop(state.charges, charge) do
      {nil, _charges} ->
        {:reply, :unheld, state}

      {{taken, credit}, charges} ->
        Process.demonitor(charge, [:flush])
        give_back(taken, credit)
        {:reply, :ok, %{state | charges: charges}}
    end
  end

  def handle_call(:stats, _from, state) do
    {:reply, Map.new(state.keys, fn {key, k} -> {key, {k.held, :queue.len(k.queue)}} end), state}
  end

  @impl true
  def handle_cast({:leave, place}, state), do: {:noreply, forget(state, place)}

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state)
      when is_map_key(state.charges, monitor) do
    {{taken, credit}, charges} = Map.pop!(state.charges, monitor)
    give_back(taken, credit)
    {:noreply, %{state | charges: charges}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.places, fn {_place, entry} -> entry.monitor == monitor end) do
      {place, _entry} -> {:noreply, forget(state, place)}
      nil -> {:noreply, state}
    end
  end

  # Each counter is emptied in one step, so sends are given back once whoever settles.
  defp give_back(taken, credit) do
    Enum.each(taken, fn {bucket, _sends} ->
      left = :atomics.exchange(Map.fetch!(credit, bucket.identity), 1, 0)
      UpstreamAdmission.return_budget(bucket, max(left, 0))
    end)
  end

  # A held place passes to the oldest waiter on its key; a waiter leaves the queue.
  defp forget(state, place) do
    case Map.pop(state.places, place) do
      {nil, _places} ->
        state

      {entry, places} ->
        Process.demonitor(entry.monitor, [:flush])
        state = %{state | places: places}
        %{held: held, queue: queue} = Map.fetch!(state.keys, entry.key)

        if entry.held?,
          do: pass(state, entry.key, held - 1, queue),
          else: put_key(state, entry.key, held, :queue.delete(place, queue))
    end
  end

  defp pass(state, key, held, queue) do
    case :queue.out(queue) do
      {{:value, next}, rest} ->
        entry = Map.fetch!(state.places, next)
        send(entry.pid, {__MODULE__, next})
        state = put_in(state.places[next], %{entry | held?: true})
        put_key(state, key, held + 1, rest)

      {:empty, _queue} ->
        put_key(state, key, held, queue)
    end
  end

  defp put_key(state, key, 0, queue) do
    if :queue.is_empty(queue),
      do: %{state | keys: Map.delete(state.keys, key)},
      else: put_in(state.keys[key], %{held: 0, queue: queue})
  end

  defp put_key(state, key, held, queue), do: put_in(state.keys[key], %{held: held, queue: queue})
end
