defmodule Lasso.RPC.ReadStepBack do
  @moduledoc """
  Moves a route behind the others on `/priority` for a method it hangs on: two reads in a row that
  timed out there with the method's whole budget and were then answered elsewhere. A read too
  heavy for every route is answered nowhere and never counts. After `@hold_ms` one read tries the
  route first; an answer brings it back and another hang holds it again.
  """
  @table :lasso_instance_state
  @hold_ms 10_000

  def hung(route, method) do
    key = {:read_step_back, route, method}
    n = with [{^key, n, _}] <- :ets.lookup(@table, key), do: n, else: (_ -> 0)
    :ets.insert(@table, {key, n + 1, now()})
  end

  def answered(route, method), do: :ets.delete(@table, {:read_step_back, route, method})

  def order(channels, method) do
    {back, front} = Enum.split_with(channels, &held?(&1, method))
    front ++ back
  end

  # The read that claims an ended hold goes to the route first and starts the next hold.
  defp held?(channel, method) do
    key = {:read_step_back, {channel.instance_id, channel.transport}, method}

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
