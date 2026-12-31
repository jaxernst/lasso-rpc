defmodule Lasso.RPC.ReadStepBack do
  @moduledoc """
  Moves a route behind the others, on reads routed by priority, for a method it hangs on: two
  reads in a row that timed out there and were then answered by another route. A read too heavy
  for every route is answered nowhere, so it never counts. After `@hold_ms` one client read tries
  the route first: any answer brings it back and another hang holds it again.

  Only reads whose routing plan has `try_hung_providers_last` count, clear or follow any of this.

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

  def order(routes, method) do
    {back, front} = Enum.split_with(routes, fn {p, t} -> held?({p.instance_id, t}, method) end)
    front ++ back
  end

  # The read that claims an ended hold goes to the route first and starts the next hold.
  defp held?(route, method) do
    key = {:read_step_back, route, method}

    case :ets.lookup(@table, key) do
      [{^key, n, at, answered} = row] when n >= 2 ->
        now() - at < @hold_ms or not replace(row, {n, now(), answered})

      _ ->
        false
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
