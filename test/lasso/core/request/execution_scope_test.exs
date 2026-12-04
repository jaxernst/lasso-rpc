defmodule Lasso.Core.Request.ExecutionScopeTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Request.ExecutionScope

  test "scope constructors validate ownership identities and absolute deadlines" do
    assert_raise ArgumentError, fn -> ExecutionScope.local(:not_a_pid) end
    assert_raise ArgumentError, fn -> ExecutionScope.local(self(), :not_a_deadline) end
    assert_raise ArgumentError, fn -> ExecutionScope.monitored(self(), :not_a_pid) end
    assert_raise ArgumentError, fn -> ExecutionScope.monitored(self(), self()) end

    scope = ExecutionScope.local(self())
    parent = self()

    task =
      Task.async(fn ->
        assert_raise ArgumentError, fn -> ExecutionScope.open(scope) end
        send(parent, :validated_non_owner)
      end)

    Task.await(task)
    assert_receive :validated_non_owner
  end

  test "a monitored scope owns exactly one caller monitor and leaves no residue" do
    caller = spawn(fn -> Process.sleep(:infinity) end)
    before = caller_monitors(self(), caller)
    scope = ExecutionScope.monitored(self(), caller)
    guard = ExecutionScope.open(scope)

    assert caller_monitors(self(), caller) == before + 1
    assert ExecutionScope.caller_alive?(guard)

    assert :ok = ExecutionScope.close(guard)
    assert caller_monitors(self(), caller) == before
    Process.exit(caller, :kill)
  end

  test "a direct local scope creates no monitor" do
    before = Process.info(self(), :monitors)
    guard = self() |> ExecutionScope.local() |> ExecutionScope.open()

    assert guard == nil
    assert Process.info(self(), :monitors) == before
    assert :ok = ExecutionScope.close(guard)
  end

  defp caller_monitors(owner, caller) do
    {:monitors, monitors} = Process.info(owner, :monitors)
    Enum.count(monitors, &(&1 == {:process, caller}))
  end
end
