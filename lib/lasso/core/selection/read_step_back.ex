defmodule Lasso.RPC.ReadStepBack do
  @moduledoc """
  Moves a route behind the others on `/priority` for a method it hangs on: two reads in a row that
  timed out there and were then answered by another route. A read too heavy for every route is
  answered nowhere, so it never counts. After `@hold_ms` one client read tries the route first:
  any answer brings it back and another hang holds it again.

  A route is an upstream instance and a transport. Profiles that use the same instance share its
  step back, as they share its circuit and its rest, because it is one endpoint that hangs. Rows
  exist only for registered methods and leave with their instance.
  """
  @table :lasso_instance_state
  @hold_ms 10_000

  def hung({instance_id, _transport} = route, method) do
    key = {:read_step_back, route, method}
    n = with [{^key, n, _}] <- :ets.lookup(@table, key), do: n, else: (_ -> 0)
    :ets.insert(@table, {key, n + 1, now()})

    # Removal deletes the added time first, so a read that outlives its instance leaves no row.
    :ets.member(@table, {:added_at, instance_id}) or :ets.delete(@table, key)
  end

  def answered(route, method), do: :ets.delete(@table, {:read_step_back, route, method})

  def order(routes, method) do
    {back, front} = Enum.split_with(routes, fn {p, t} -> held?({p.instance_id, t}, method) end)
    front ++ back
  end

  # The read that claims an ended hold goes to the route first and starts the next hold.
  defp held?(route, method) do
    key = {:read_step_back, route, method}

    case :ets.lookup(@table, key) do
      [{^key, n, at}] when n >= 2 ->
        now() - at < @hold_ms or
          :ets.select_replace(@table, [{{key, n, at}, [], [{{{:const, key}, n, now()}}]}]) == 0

      _ ->
        false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
