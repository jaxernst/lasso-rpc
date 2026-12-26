defmodule Lasso.RPC.SplitWindowTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.SplitWindow

  test "a restarted window outlives the pieces that were waiting on it, and they go on without a place" do
    name = :"split_window_#{System.unique_integer([:positive])}"
    {:ok, supervisor} = Supervisor.start_link([{SplitWindow, name: name}], strategy: :one_for_one)
    test = self()
    key = {1, "a"}

    for _holder <- 1..4 do
      spawn(fn ->
        send(test, {:held, SplitWindow.enter(key, deadline(1_000), name)})
        Process.sleep(:infinity)
      end)
    end

    for _held <- 1..4, do: assert_receive({:held, {:ok, _place}})

    for wait_ms <- [350, 400, 450, 500] do
      spawn(fn -> send(test, {:waited, SplitWindow.enter(key, deadline(wait_ms), name)}) end)
    end

    Process.sleep(100)
    Process.exit(Process.whereis(name), :kill)

    for _waiter <- 1..4, do: assert_receive({:waited, {:ok, nil}}, 1_000)
    Process.sleep(600)
    assert Process.alive?(supervisor)
    assert {:ok, _place} = SplitWindow.enter(key, deadline(0), name)
  end

  test "a place the window does not know is withdrawn without harm" do
    name = :"split_window_#{System.unique_integer([:positive])}"
    start_supervised!({SplitWindow, name: name})
    window = Process.whereis(name)

    assert GenServer.call(name, {:withdraw, make_ref()}) == :withdrawn
    assert Process.whereis(name) == window
  end

  defp deadline(ms), do: System.monotonic_time(:microsecond) + ms * 1_000
end
