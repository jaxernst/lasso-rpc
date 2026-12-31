defmodule Lasso.RPC.ReadStepBack do
  @moduledoc """
  Moves a route behind the others, on reads routed by priority, for a method it hangs on: two
  reads in a row that timed out there and then got a result from another route. An error from the
  other route, such as a revert, neither counts the hang nor resets the count. A read too heavy
  for every route gets no result, so it never counts. After `@hold_ms` one client read tries the
  route first: any answer brings it back and another hang holds it again.

  A route that stepped back is a last resort: a send to any other route keeps no time for it.

  Only client reads count, clear and follow this, and only while their routing plan has
  `try_hung_providers_last`. One under way when that is turned off may still count a hang it saw
  before.

  An answer outweighs every hang whose try began before it, so each row keeps the time of the
  last one.

  A route is an upstream instance and a transport. Profiles with the setting that use the same
  instance share its step back, as they share its circuit and its rest, because it is one endpoint
  that hangs. Rows exist only for registered methods and leave with their instance.
  """
  @table :lasso_instance_state
  @hold_ms 10_000

  @doc "Counts a hang whose try began at `began`, in monotonic milliseconds."
  def hung(route, method, began) do
    key = {:read_step_back, route, method}

    while_added(route, key, began, fn added ->
      case :ets.lookup(@table, key) do
        [] ->
          :ets.insert_new(@table, {key, 1, now(), added})

        # Of two hangs that end together, one may go uncounted.
        [{^key, n, _at, answered} = row] when began >= answered ->
          replace(row, {n + 1, now(), answered})

        _answered_since ->
          false
      end
    end)
  end

  def answered(route, method) do
    key = {:read_step_back, route, method}
    now = now()
    while_added(route, key, now, fn _added -> :ets.insert(@table, {key, 0, now, now}) end)
  end

  @doc """
  Moves the held routes behind the others, and lists every route that stepped back: those and the
  one this read tries again.
  """
  @spec order([{map(), :http | :ws}], String.t()) ::
          {[{map(), :http | :ws}], [{String.t(), :http | :ws}]}
  def order(routes, method) do
    states = Enum.map(routes, fn {p, t} -> {{p, t}, state({p.instance_id, t}, method)} end)
    {back, front} = Enum.split_with(states, &match?({_, :held}, &1))

    {Enum.map(front ++ back, &elem(&1, 0)),
     for({{p, t}, state} when state != :ordinary <- states, do: {p.instance_id, t})}
  end

  # The read that claims an ended hold goes to the route first and starts the next hold.
  defp state(route, method) do
    key = {:read_step_back, route, method}

    case :ets.lookup(@table, key) do
      [{^key, n, at, answered} = row] when n >= 2 ->
        if now() - at >= @hold_ms and replace(row, {n, now(), answered}),
          do: :retried,
          else: :held

      _ ->
        :ordinary
    end
  end

  # Removal deletes the added time before the rows, so a read that outlives its instance, or began
  # before the instance was added again, leaves no row.
  defp while_added({instance_id, _transport}, key, began, write) do
    added = :ets.lookup(@table, {:added_at, instance_id})

    with [{_, at}] when began >= at <- added do
      write.(at)
      :ets.lookup(@table, {:added_at, instance_id}) == added or :ets.delete(@table, key)
    end
  end

  defp replace({key, _, _, _} = row, {n, at, answered}) do
    :ets.select_replace(@table, [{row, [], [{{{:const, key}, n, at, answered}}]}]) == 1
  end

  def now, do: System.monotonic_time(:millisecond)
end
