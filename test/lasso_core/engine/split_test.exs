defmodule LassoCore.Engine.SplitTest do
  use ExUnit.Case, async: true

  alias LassoCore.Engine.Split

  @plan %{
    pieces: [{1, 10}, {11, 20}, {21, 30}],
    sends: 7,
    providers: ["a", "b"],
    parallel: 1,
    deadline_us: 5_000_000,
    floor_us: 250_000,
    max_pieces: 32,
    tail: false
  }

  defp ok(provider, comparison \\ :compared),
    do: {:ok, %{provider: provider, comparison: comparison, peer_sends: 0, sends: 1}}

  defp failed(provider, class, extra \\ %{}),
    do: {:failed, Map.merge(%{provider: provider, class: class, sends: 1}, extra)}

  # Runs events in order and returns the final state and each event's commands, with the
  # attempt deadlines left out.
  defp run(plan, events) do
    Enum.map_reduce(events, Split.new(plan), fn event, state ->
      {state, commands} = Split.step(state, event, 0)
      {Enum.map(commands, &without_until/1), state}
    end)
    |> then(fn {commands, state} -> {state, commands} end)
  end

  defp without_until({:header, ref, _until, pin}), do: {:header, ref, pin}

  defp without_until({:piece, ref, index, range, excluded, _until}),
    do: {:piece, ref, index, range, excluded}

  defp without_until(command), do: command

  defp totals(reserved, most \\ 1, pieces \\ 3),
    do: %{pieces: pieces, reserved: reserved, most_in_flight: most}

  test "one child at a time: header, newest piece first, header again, join, one answer" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, ok("b", :settled)},
        {:piece, 4, ok("a")},
        {:header, 5, {:ok, "h"}, 1},
        {:join, :ok}
      ])

    assert commands == [
             [{:header, 1, nil}],
             [{:piece, 2, 3, {21, 30}, []}],
             [{:piece, 3, 2, {11, 20}, []}],
             [{:piece, 4, 1, {1, 10}, []}],
             [{:header, 5, "a"}],
             [{:join, [4, 3, 2], {30, "h"}}],
             [{:finish, {:served, %{sources: ["a", "b", "a"], comparison: :compared}, totals(5)}}]
           ]
  end

  test "a failover is the piece started again without the provider that failed it" do
    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :retry)}])

    assert List.last(commands) == [{:piece, 3, 3, {21, 30}, ["a"]}]
  end

  test "a piece no provider is left for ends the read, never a shorter list" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :retry)},
        {:piece, 3, failed("b", :retry)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:piece, {21, 30}}, totals(3)}}]
  end

  test "providers that all rest answer busy with the earliest retry time" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :rate, %{retry_at_us: 9_000_000})},
        {:piece, 3, failed("b", :rate, %{retry_at_us: 8_000_000})}
      ])

    assert List.last(commands) == [{:finish, {:busy, 8_000_000, totals(3)}}]
  end

  test "a final failure is the answer at once" do
    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :final)}])

    assert List.last(commands) == [{:finish, {:error, {:piece, {21, 30}}, totals(2)}}]
  end

  test "a first header read with no block goes once more to another provider, and a second ends the read" do
    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:failed, "a"}, 1}, {:header, 2, {:ok, "h"}, 1}])

    assert commands == [[{:header, 1, nil}], [{:header, 2, "b"}], [{:piece, 3, 3, {21, 30}, []}]]

    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:failed, "b"}, 1}, {:header, 2, {:failed, "a"}, 1}])

    assert commands == [
             [{:header, 1, nil}],
             [{:header, 2, "a"}],
             [{:finish, {:error, :header, totals(2, 0)}}]
           ]

    {_state, commands} =
      run(%{@plan | providers: ["a"]}, [:start, {:header, 1, {:failed, "a"}, 1}])

    assert List.last(commands) == [{:finish, {:error, :header, totals(1, 0)}}]

    {_state, commands} = run(%{@plan | sends: 1}, [:start, {:header, 1, {:failed, "a"}, 1}])
    assert List.last(commands) == [{:finish, {:error, :header, totals(1, 0)}}]
  end

  test "a gone caller cancels the running children and ends the read" do
    {_state, commands} =
      run(%{@plan | parallel: 4}, [:start, {:header, 1, {:ok, "h"}, 1}, :caller_gone])

    assert List.last(commands) == [
             {:cancel, [2, 3, 4]},
             {:finish, {:error, :caller_gone, totals(4, 3)}}
           ]
  end

  test "the header pair counts in the allowance" do
    {_state, commands} =
      run(%{@plan | sends: 4}, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, ok("a")},
        {:piece, 4, ok("a")}
      ])

    assert List.last(commands) == [{:finish, {:error, :no_sends, totals(4)}}]
  end

  test "an allowance spent by an earlier whole send leaves fewer for failover" do
    {_state, commands} =
      run(Map.put(@plan, :spent, 3), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :retry)}
      ])

    assert List.last(commands) == [{:piece, 3, 3, {21, 30}, ["a"]}]

    {_state, commands} =
      run(Map.put(@plan, :spent, 5), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :retry)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:piece, {21, 30}}, totals(7)}}]
  end

  test "a child refused before sending returns its reservation" do
    refused = {:failed, %{provider: "a", class: :retry, sends: 0}}

    {state, _commands} =
      run(@plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, refused}])

    assert state.spent == 2
  end

  test "a failing child cancels the others, and a late answer frees its bytes with no send" do
    {state, commands} =
      run(%{@plan | parallel: 4}, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :final)},
        {:piece, 3, ok("b")},
        {:piece, 4, failed("b", :retry)}
      ])

    assert commands == [
             [{:header, 1, nil}],
             [
               {:piece, 2, 3, {21, 30}, []},
               {:piece, 3, 2, {11, 20}, []},
               {:piece, 4, 1, {1, 10}, []}
             ],
             [{:cancel, [3, 4]}, {:finish, {:error, {:piece, {21, 30}}, totals(4, 3)}}],
             [{:release, 3}],
             [{:release, 4}]
           ]

    assert state.spent == 4
  end

  test "four at once keep at most four children in flight" do
    plan = %{
      @plan
      | parallel: 4,
        sends: 10,
        pieces: for(i <- 0..5, do: {i * 10 + 1, i * 10 + 10})
    }

    {_state, [_header, started | _]} = run(plan, [:start, {:header, 1, {:ok, "h"}, 1}])
    assert length(started) == 4
  end

  test "a piece every provider refuses for size is halved, again while the allowance has room" do
    plan = %{@plan | pieces: [{1, 9}, {10, 19}], providers: ["a"], sends: 6}

    {_state, commands} =
      run(plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :size)}])

    assert List.last(commands) == [{:piece, 3, 2, {10, 14}, []}]

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, ok("a")},
        {:piece, 4, ok("a")},
        {:piece, 5, ok("a")},
        {:header, 6, {:ok, "h"}, 1},
        {:join, :ok}
      ])

    assert List.last(commands) == [
             {:finish, {:served, %{sources: ["a", "a", "a"], comparison: :compared}, totals(6)}}
           ]

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, failed("a", :size)}
      ])

    assert [{:finish, {:error, {:size, nil}, _totals}}] = List.last(commands)

    {_state, commands} =
      run(%{plan | sends: 36}, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, failed("a", :size)}
      ])

    assert List.last(commands) == [{:piece, 4, 2, {10, 12}, []}]
  end

  test "a provider that refused a width gets only narrower pieces, and none is sent to no one" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], sends: 36}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, failed("b", :size)},
        {:piece, 4, ok("a")},
        {:piece, 5, ok("b")}
      ])

    assert Enum.slice(commands, 2..-1//1) == [
             [{:piece, 3, 2, {11, 20}, ["a"]}],
             [{:piece, 4, 2, {11, 15}, []}],
             [{:piece, 5, 3, {16, 20}, []}],
             [{:piece, 6, 1, {1, 5}, []}]
           ]
  end

  test "once every provider refused the narrowest width the piece cap allows, the read ends" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], providers: ["a"], sends: 36, max_pieces: 4}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, failed("a", :size)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:size, nil}, totals(3, 1, 3)}}]
  end

  test "a halving past the piece cap ends the read, naming a width only when one was served" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], sends: 36, max_pieces: 2}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("b", :retry)},
        {:piece, 4, failed("a", :size)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:size, 10}, totals(4, 1, 2)}}]
  end

  test "pieces still running when another is halved keep their place in block order" do
    plan = %{@plan | providers: ["a"], parallel: 4}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 4, failed("a", :size)},
        {:piece, 3, ok("a")},
        {:piece, 2, ok("a")},
        {:piece, 5, ok("a")},
        {:piece, 6, ok("a")},
        {:header, 7, {:ok, "h"}, 1},
        {:join, :ok}
      ])

    assert Enum.slice(commands, 2..-1//1) == [
             [{:piece, 5, 1, {1, 5}, []}, {:piece, 6, 2, {6, 10}, []}],
             [],
             [],
             [],
             [{:header, 7, "a"}],
             [{:join, [5, 6, 3, 2], {30, "h"}}],
             [
               {:finish,
                {:served, %{sources: ["a", "a", "a", "a"], comparison: :compared},
                 totals(7, 4, 4)}}
             ]
           ]
  end

  test "the newest piece is never halved while it reaches the unsettled depth" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], providers: ["a"], sends: 6, tail: true}

    {_state, commands} =
      run(plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :size)}])

    assert [{:finish, {:error, {:size, nil}, _totals}}] = List.last(commands)
  end

  test "a closing header that names another hash rereads the tail elsewhere; a second ends the read" do
    events = [
      :start,
      {:header, 1, {:ok, "h"}, 1},
      {:piece, 2, ok("a")},
      {:piece, 3, ok("a")},
      {:piece, 4, ok("a")},
      {:header, 5, {:ok, "moved"}, 1},
      {:piece, 6, ok("b")}
    ]

    {_state, commands} = run(@plan, events ++ [{:header, 7, {:ok, "moved"}, 1}, {:join, :ok}])

    assert Enum.slice(commands, 5..-1//1) == [
             [{:discard, 2}, {:piece, 6, 3, {21, 30}, ["a"]}],
             [{:header, 7, "b"}],
             [{:join, [4, 3, 6], {30, "moved"}}],
             [{:finish, {:served, %{sources: ["a", "a", "b"], comparison: :compared}, totals(7)}}]
           ]

    {_state, commands} = run(@plan, events ++ [{:header, 7, {:ok, "again"}, 1}])
    assert List.last(commands) == [{:finish, {:error, :tail_moving, totals(7)}}]
  end

  test "a closing header with no block, or a last-block row off the anchor, rereads the tail elsewhere" do
    served = [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, ok("a")}, {:piece, 3, ok("a")}]
    served = served ++ [{:piece, 4, ok("a")}]

    {_state, commands} =
      run(
        @plan,
        served ++ [{:header, 5, :failed, 1}, {:piece, 6, ok("b")}, {:header, 7, {:ok, "h"}, 1}]
      )

    assert Enum.slice(commands, 5..-1//1) == [
             [{:discard, 2}, {:piece, 6, 3, {21, 30}, ["a"]}],
             [{:header, 7, "b"}],
             [{:join, [4, 3, 6], {30, "h"}}]
           ]

    off = served ++ [{:header, 5, {:ok, "h"}, 1}, {:join, {:error, :off_anchor}}]
    {_state, commands} = run(@plan, off ++ [{:piece, 6, ok("b")}])

    assert Enum.slice(commands, 6..-1//1) == [
             [{:discard, 2}, {:piece, 6, 3, {21, 30}, ["a"]}],
             [{:header, 7, "b"}]
           ]

    {_state, commands} =
      run(
        @plan,
        off ++ [{:piece, 6, ok("b")}, {:header, 7, {:ok, "h"}, 1}, {:join, {:error, :off_anchor}}]
      )

    assert List.last(commands) == [{:finish, {:error, :tail_moving, totals(7)}}]
  end

  test "with no other provider for the tail, a mismatch ends the read" do
    {_state, commands} =
      run(%{@plan | providers: ["a"]}, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, ok("a")},
        {:piece, 4, ok("a")},
        {:header, 5, {:ok, "moved"}, 1}
      ])

    assert List.last(commands) == [{:finish, {:error, :tail_moving, totals(5)}}]
  end

  test "a read past its deadline cancels its children and ends" do
    {_state, commands} =
      run(%{@plan | parallel: 2}, [:start, {:header, 1, {:ok, "h"}, 1}, :timeout])

    assert List.last(commands) == [
             {:cancel, [2, 3]},
             {:finish, {:error, :deadline, totals(3, 2)}}
           ]
  end
end
