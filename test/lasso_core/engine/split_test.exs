defmodule LassoCore.Engine.SplitTest do
  use ExUnit.Case, async: true

  alias LassoCore.Engine.Split

  @plan %{
    pieces: [{1, 10}, {11, 20}, {21, 30}],
    sends: 9,
    providers: ["a", "b"],
    parallel: 1,
    deadline_us: 5_000_000,
    floor_us: 250_000,
    max_pieces: 32,
    unsettled: nil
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

  defp without_until({:piece, ref, index, range, excluded, _until, pin}),
    do: {:piece, ref, index, range, excluded, pin}

  defp without_until(command), do: command

  defp totals(reserved, most \\ 1, pieces \\ 3),
    do: %{pieces: pieces, reserved: reserved, most_in_flight: most}

  test "the opening header and the older pieces start together; the newest piece goes first once its header is in" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("b", :settled)},
        {:piece, 3, ok("a")},
        {:header, 4, {:ok, "h"}, 1},
        {:piece, 5, ok("a")},
        {:join, :ok}
      ])

    assert commands == [
             [{:header, 1, "a"}, {:piece, 2, 2, {11, 20}, [], nil}],
             [],
             [{:piece, 3, 3, {21, 30}, [], "a"}],
             [{:header, 4, "a"}, {:piece, 5, 1, {1, 10}, [], nil}],
             [],
             [{:join, [5, 2, 3], {30, "h"}}],
             [{:finish, {:served, %{sources: ["a", "b", "a"], comparison: :compared}, totals(5)}}]
           ]
  end

  test "the newest piece starts before a piece that failed over" do
    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :retry)}])

    assert List.last(commands) == [{:piece, 3, 3, {21, 30}, [], "a"}]
  end

  test "a compared read leaves the newest piece unpinned and closes on the provider that read it" do
    {_state, commands} =
      run(Map.put(@plan, :compared, true), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, ok("b")}
      ])

    assert Enum.drop(commands, 2) == [
             [{:piece, 3, 3, {21, 30}, [], nil}],
             [{:header, 4, "b"}, {:piece, 5, 1, {1, 10}, [], nil}]
           ]
  end

  test "an unchecked newest piece of a compared read is read once more, pinned" do
    {_state, commands} =
      run(Map.put(@plan, :compared, true), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, ok("b", :not_compared)},
        {:piece, 4, ok("a", :none)}
      ])

    assert Enum.drop(commands, 3) == [
             [{:discard, 3}, {:piece, 4, 3, {21, 30}, [], "a"}],
             [{:header, 5, "a"}, {:piece, 6, 1, {1, 10}, [], nil}]
           ]
  end

  @newest_held [
    :start,
    {:header, 1, {:ok, "h"}, 1},
    {:piece, 2, {:ok, %{provider: "a", comparison: :compared, peer_sends: 0, sends: 1}}},
    {:piece, 3, {:ok, %{provider: "a", comparison: :compared, peer_sends: 0, sends: 1}}}
  ]

  test "a failover is the piece started again without the provider that failed it" do
    {_state, commands} = run(@plan, @newest_held ++ [{:piece, 5, failed("a", :retry)}])

    assert List.last(commands) == [{:piece, 6, 1, {1, 10}, ["a"], nil}]
  end

  test "a piece no provider is left for ends the read with that piece's error" do
    {_state, commands} =
      run(
        @plan,
        @newest_held ++
          [
            {:header, 4, {:ok, "h"}, 1},
            {:piece, 5, failed("a", :retry)},
            {:piece, 6, failed("b", :retry)}
          ]
      )

    assert List.last(commands) == [{:finish, {:error, {:piece, {1, 10}}, totals(6)}}]
  end

  test "providers that all rest answer busy with the earliest retry time" do
    {_state, commands} =
      run(
        @plan,
        @newest_held ++
          [
            {:header, 4, {:ok, "h"}, 1},
            {:piece, 5, failed("a", :rate, %{retry_at_us: 9_000_000})},
            {:piece, 6, failed("b", :rate, %{retry_at_us: 8_000_000})}
          ]
      )

    assert List.last(commands) == [{:finish, {:busy, 8_000_000, totals(6)}}]
  end

  test "a final failure is the answer at once" do
    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, failed("a", :final)}])

    assert List.last(commands) == [{:finish, {:error, {:piece, {11, 20}}, totals(2)}}]
  end

  test "a first header read with no block goes once more to another provider, and a second ends the read" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, :no_block, 1},
        {:header, 3, {:ok, "h"}, 1},
        {:piece, 2, ok("a")}
      ])

    assert commands == [
             [{:header, 1, "a"}, {:piece, 2, 2, {11, 20}, [], nil}],
             [{:header, 3, "b"}],
             [],
             [{:piece, 4, 3, {21, 30}, [], "b"}]
           ]

    {_state, commands} =
      run(@plan, [:start, {:header, 1, {:failed, "a"}, 1}, {:header, 3, {:failed, "b"}, 1}])

    assert List.last(commands) == [{:cancel, [2]}, {:finish, {:error, :header, totals(3)}}]

    {_state, commands} =
      run(%{@plan | providers: ["a"]}, [:start, {:header, 1, {:failed, "a"}, 1}])

    assert List.last(commands) == [{:cancel, [2]}, {:finish, {:error, :header, totals(2)}}]

    {_state, commands} = run(%{@plan | sends: 2}, [:start, {:header, 1, {:failed, "a"}, 1}])
    assert List.last(commands) == [{:cancel, [2]}, {:finish, {:error, :header, totals(2)}}]
  end

  test "a failed header that names no provider goes once more to another than the one asked" do
    {_state, commands} = run(@plan, [:start, {:header, 1, :failed, 0}])
    assert List.last(commands) == [{:header, 3, "b"}]
  end

  test "a gone caller cancels the running children and ends the read" do
    {_state, commands} =
      run(%{@plan | parallel: 4}, [:start, {:header, 1, {:ok, "h"}, 1}, :caller_gone])

    assert List.last(commands) == [
             {:cancel, [2, 3, 4]},
             {:finish, {:error, :caller_gone, totals(4, 3)}}
           ]
  end

  test "held pieces past the size of one answer cancel the running children and end the read" do
    {_state, commands} =
      run(%{@plan | parallel: 2}, [:start, {:header, 1, {:ok, "h"}, 1}, :too_large])

    assert List.last(commands) == [
             {:cancel, [2, 3]},
             {:finish, {:error, :too_large, totals(3, 2)}}
           ]
  end

  test "the closing header counts in the allowance" do
    {_state, commands} = run(%{@plan | sends: 3}, @newest_held)
    assert List.last(commands) == [{:finish, {:error, :no_sends, totals(3)}}]
  end

  test "other failovers never spend the three sends kept for the newest piece's first move" do
    events = @newest_held ++ [{:header, 4, {:ok, "h"}, 1}, {:piece, 5, failed("a", :retry)}]

    {_state, commands} = run(@plan, events)
    assert List.last(commands) == [{:piece, 6, 1, {1, 10}, ["a"], nil}]

    {_state, commands} = run(Map.put(@plan, :spent, 1), events)
    assert List.last(commands) == [{:finish, {:error, {:piece, {1, 10}}, totals(6)}}]
  end

  test "a whole send already spent still leaves the move its three sends" do
    {_state, commands} =
      run(Map.put(@plan, :spent, 1), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("b")},
        {:piece, 3, failed("a", :retry)},
        {:header, 4, {:ok, "h"}, 1},
        {:piece, 5, ok("b")},
        {:piece, 6, ok("b")},
        {:header, 7, {:ok, "h"}, 1},
        {:join, :ok}
      ])

    assert Enum.at(commands, 3) == [{:header, 4, "b"}, {:piece, 5, 1, {1, 10}, [], nil}]

    assert List.last(commands) == [
             {:finish, {:served, %{sources: ["b", "b", "b"], comparison: :compared}, totals(8)}}
           ]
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
             [
               {:header, 1, "a"},
               {:piece, 2, 2, {11, 20}, [], nil},
               {:piece, 3, 1, {1, 10}, [], nil}
             ],
             [{:piece, 4, 3, {21, 30}, [], "a"}],
             [{:cancel, [3, 4]}, {:finish, {:error, {:piece, {11, 20}}, totals(4, 3)}}],
             [{:release, 3}],
             [{:release, 4}]
           ]

    assert state.spent == 4
  end

  test "four at once keep at most four children in flight" do
    plan = %{
      @plan
      | parallel: 4,
        sends: 12,
        pieces: for(i <- 0..5, do: {i * 10 + 1, i * 10 + 10})
    }

    {_state, [started]} = run(plan, [:start])
    assert length(for {:piece, _, _, _, _, _} <- started, do: :piece) == 4
  end

  test "a piece every provider refuses for size is halved, again while the allowance has room" do
    plan = %{@plan | pieces: [{1, 9}, {10, 19}], providers: ["a"], sends: 9}
    newest_refused = [:start, {:header, 1, {:ok, "h"}, 1}, {:piece, 2, ok("a")}]

    {_state, commands} = run(plan, newest_refused ++ [{:piece, 3, failed("a", :size)}])
    assert List.last(commands) == [{:piece, 4, 3, {15, 19}, [], "a"}]

    {_state, commands} =
      run(
        plan,
        newest_refused ++
          [
            {:piece, 3, failed("a", :size)},
            {:piece, 4, ok("a")},
            {:header, 5, {:ok, "h"}, 1},
            {:piece, 6, ok("a")},
            {:join, :ok}
          ]
      )

    assert Enum.at(commands, 4) == [{:header, 5, "a"}, {:piece, 6, 2, {10, 14}, [], nil}]

    assert List.last(commands) == [
             {:finish, {:served, %{sources: ["a", "a", "a"], comparison: :compared}, totals(6)}}
           ]

    {_state, commands} =
      run(
        plan,
        newest_refused ++ [{:piece, 3, failed("a", :size)}, {:piece, 4, failed("a", :size)}]
      )

    assert [{:finish, {:error, {:size, 9}, _totals}}] = List.last(commands)

    {_state, commands} =
      run(
        %{plan | sends: 36},
        newest_refused ++ [{:piece, 3, failed("a", :size)}, {:piece, 4, failed("a", :size)}]
      )

    assert List.last(commands) == [{:piece, 5, 4, {18, 19}, [], "a"}]
  end

  test "a provider that refused a width gets only narrower pieces, and none is sent to no one" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], sends: 36}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :size)},
        {:piece, 3, ok("a")},
        {:piece, 5, failed("b", :size)},
        {:piece, 6, ok("a")}
      ])

    assert Enum.slice(commands, 3..-1//1) == [
             [{:header, 4, "a"}, {:piece, 5, 1, {1, 10}, ["a"], nil}],
             [{:piece, 6, 1, {1, 5}, [], nil}],
             [{:piece, 7, 2, {6, 10}, [], nil}]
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

    assert List.last(commands) == [{:finish, {:error, {:size, nil}, totals(3, 1, 4)}}]
  end

  test "a halving past the piece cap ends the read, naming a width only when one was served" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], sends: 36, max_pieces: 2}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("b", :retry)},
        {:piece, 3, ok("a")},
        {:header, 4, {:ok, "h"}, 1},
        {:piece, 5, failed("a", :size)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:size, 10}, totals(5, 1, 2)}}]
  end

  test "pieces still running when another is halved keep their place in block order" do
    plan = %{@plan | providers: ["a"], parallel: 4, sends: 10}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 3, failed("a", :size)},
        {:piece, 4, ok("a")},
        {:piece, 2, ok("a")},
        {:piece, 5, ok("a")},
        {:piece, 6, ok("a")},
        {:header, 7, {:ok, "h"}, 1},
        {:join, :ok}
      ])

    assert Enum.slice(commands, 1..-1//1) == [
             [{:piece, 4, 3, {21, 30}, [], "a"}],
             [{:piece, 5, 1, {1, 5}, [], nil}, {:piece, 6, 2, {6, 10}, [], nil}],
             [{:header, 7, "a"}],
             [],
             [],
             [],
             [{:join, [5, 6, 2, 4], {30, "h"}}],
             [
               {:finish,
                {:served, %{sources: ["a", "a", "a", "a"], comparison: :compared},
                 totals(7, 4, 4)}}
             ]
           ]
  end

  test "the newest piece is never halved with a seam inside the unsettled depth" do
    plan = %{@plan | pieces: [{1, 10}, {11, 20}], providers: ["a"], sends: 9, unsettled: 15}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("a", :size)}
      ])

    assert [{:finish, {:error, {:size, 10}, _totals}}] = List.last(commands)
  end

  test "a closing header that names another hash moves both headers and the newest piece; a second ends the read" do
    events =
      @newest_held ++
        [
          {:header, 4, {:ok, "moved"}, 1},
          {:piece, 5, ok("a")},
          {:header, 6, {:ok, "moved"}, 1},
          {:piece, 7, ok("b")}
        ]

    {_state, commands} = run(@plan, events ++ [{:header, 8, {:ok, "moved"}, 1}, {:join, :ok}])

    assert Enum.slice(commands, 4..-1//1) == [
             [{:discard, 3}, {:header, 6, "b"}],
             [],
             [{:piece, 7, 3, {21, 30}, ["a"], "b"}],
             [{:header, 8, "b"}],
             [{:join, [5, 2, 7], {30, "moved"}}],
             [{:finish, {:served, %{sources: ["a", "a", "b"], comparison: :compared}, totals(8)}}]
           ]

    {_state, commands} = run(@plan, events ++ [{:header, 8, {:ok, "again"}, 1}])
    assert List.last(commands) == [{:finish, {:error, :tail_moving, totals(8)}}]

    three = %{@plan | providers: ["a", "b", "c"], sends: 12}
    {_state, commands} = run(three, events ++ [{:header, 8, {:ok, "again"}, 1}])
    assert List.last(commands) == [{:discard, 7}, {:header, 9, "c"}]
  end

  test "a closing header with no block or a failed read, or a last-block row off the anchor, moves the newest piece" do
    for closing <- [:no_block, {:failed, "a"}, :failed] do
      {_state, commands} = run(@plan, @newest_held ++ [{:header, 4, closing, 1}])
      assert List.last(commands) == [{:discard, 3}, {:header, 6, "b"}]
    end

    off =
      @newest_held ++
        [{:header, 4, {:ok, "h"}, 1}, {:piece, 5, ok("a")}, {:join, {:error, :off_anchor}}]

    {_state, commands} = run(@plan, off)
    assert List.last(commands) == [{:discard, 3}, {:header, 6, "b"}]

    {_state, commands} =
      run(
        @plan,
        off ++
          [
            {:header, 6, {:ok, "h"}, 1},
            {:piece, 7, ok("b")},
            {:header, 8, {:ok, "h"}, 1},
            {:join, {:error, :off_anchor}}
          ]
      )

    assert Enum.slice(commands, -4..-1//1) == [
             [{:piece, 7, 3, {21, 30}, ["a"], "b"}],
             [{:header, 8, "b"}],
             [{:join, [5, 2, 7], {30, "h"}}],
             [{:finish, {:error, :newest_unread, totals(8)}}]
           ]
  end

  test "one provider that disagrees with itself ends the read unread, a failed header with its error" do
    plan = %{@plan | providers: ["a"]}

    {_state, commands} = run(plan, @newest_held ++ [{:header, 4, {:ok, "moved"}, 1}])
    assert List.last(commands) == [{:cancel, [5]}, {:finish, {:error, :newest_unread, totals(5)}}]

    {_state, commands} = run(plan, @newest_held ++ [{:header, 4, {:failed, "a"}, 1}])
    assert List.last(commands) == [{:cancel, [5]}, {:finish, {:error, :header, totals(5)}}]
  end

  test "a newest piece that fails moves with its headers to every provider left, once more to the last, then ends with its error" do
    failing = [
      :start,
      {:header, 1, {:ok, "h"}, 1},
      {:piece, 2, ok("a")},
      {:piece, 3, failed("a", :retry)},
      {:header, 4, {:ok, "h"}, 1},
      {:piece, 5, ok("a")},
      {:piece, 6, failed("b", :retry)}
    ]

    {_state, commands} =
      run(
        %{@plan | sends: 12},
        failing ++ [{:header, 7, {:ok, "h"}, 1}, {:piece, 8, failed("b", :retry)}]
      )

    assert Enum.drop(commands, 3) == [
             [{:header, 4, "b"}, {:piece, 5, 1, {1, 10}, [], nil}],
             [],
             [{:piece, 6, 3, {21, 30}, ["a"], "b"}],
             [{:header, 7, "b"}],
             [{:piece, 8, 3, {21, 30}, ["a"], "b"}],
             [{:finish, {:error, {:piece, {21, 30}}, totals(8)}}]
           ]

    {_state, commands} =
      run(%{@plan | providers: ["a", "b", "c"]}, failing ++ [{:header, 7, {:ok, "h"}, 1}])

    assert Enum.drop(commands, 6) == [
             [{:header, 7, "c"}],
             [{:piece, 8, 3, {21, 30}, ["b", "a"], "c"}]
           ]
  end

  test "a piece that failed where no provider is left at its width is cut to the widest width another takes" do
    plan = %{@plan | sends: 20} |> Map.put(:declared, %{"a" => 10, "b" => 4})

    {state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :retry)},
        {:piece, 3, ok("a")}
      ])

    assert List.last(commands) == [{:header, 4, "a"}, {:piece, 5, 2, {11, 14}, [], nil}]
    assert state.count == 5

    assert Enum.map(1..5, &state.pieces[&1].range) ==
             [{1, 10}, {11, 14}, {15, 17}, {18, 20}, {21, 30}]
  end

  test "a cut that the allowance cannot hold reads the piece once more from the provider that failed it" do
    plan = Map.put(@plan, :declared, %{"a" => 10, "b" => 4})

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, failed("a", :retry)},
        {:piece, 3, ok("a")},
        {:piece, 5, failed("a", :retry)}
      ])

    assert Enum.at(commands, 3) == [{:header, 4, "a"}, {:piece, 5, 2, {11, 20}, ["b"], nil}]

    assert List.last(commands) == [
             {:cancel, [4]},
             {:finish, {:error, {:piece, {11, 20}}, totals(5)}}
           ]
  end

  test "with no other provider, a piece is read once more where it failed, but not after a rest or a size refusal" do
    plan = %{@plan | providers: ["a"], sends: 12}
    opened = [:start, {:header, 1, {:ok, "h"}, 1}]

    {_state, commands} =
      run(
        plan,
        opened ++
          [
            {:piece, 2, failed("a", :retry)},
            {:piece, 3, ok("a")},
            {:piece, 5, failed("a", :retry)}
          ]
      )

    assert Enum.at(commands, 3) == [{:header, 4, "a"}, {:piece, 5, 2, {11, 20}, [], nil}]

    assert List.last(commands) == [
             {:cancel, [4]},
             {:finish, {:error, {:piece, {11, 20}}, totals(5)}}
           ]

    {_state, commands} =
      run(plan, opened ++ [{:piece, 2, failed("a", :rate, %{retry_at_us: 9_000_000})}])

    assert List.last(commands) == [{:finish, {:busy, 9_000_000, totals(2)}}]
  end

  test "a newest piece with no provider left at its width is cut, and its last part moves with both headers" do
    plan = %{@plan | sends: 20} |> Map.put(:declared, %{"a" => 10, "b" => 4})

    {state, commands} =
      run(plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("a", :rate, %{retry_at_us: 9_000_000})}
      ])

    assert List.last(commands) == [{:header, 4, "b"}, {:piece, 5, 3, {21, 24}, [], nil}]

    assert Enum.map(1..5, &state.pieces[&1].range) ==
             [{1, 10}, {11, 20}, {21, 24}, {25, 27}, {28, 30}]
  end

  test "a compared read moves an unpinned newest piece without the provider that failed it" do
    {_state, commands} =
      run(Map.put(@plan, :compared, true), [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("b", :retry)},
        {:header, 4, {:ok, "h"}, 1},
        {:piece, 5, ok("a")}
      ])

    assert Enum.at(commands, 3) == [{:header, 4, "a"}, {:piece, 5, 1, {1, 10}, [], nil}]
    assert List.last(commands) == [{:piece, 6, 3, {21, 30}, ["b"], nil}]
  end

  test "a move whose opening header finds no block ends the read unread, not with the earlier error" do
    {_state, commands} =
      run(@plan, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("a", :retry)},
        {:header, 4, :no_block, 1}
      ])

    assert List.last(commands) == [
             {:cancel, [5]},
             {:finish, {:error, :newest_unread, totals(5)}}
           ]
  end

  test "the opening header goes to the first provider whose stated width takes the newest piece" do
    {_state, commands} = run(Map.put(@plan, :declared, %{"a" => 5}), [:start])
    assert commands == [[{:header, 1, "b"}, {:piece, 2, 2, {11, 20}, ["a"], nil}]]
  end

  test "a move starts only when the allowance holds all three of its sends" do
    {_state, commands} =
      run(%{@plan | sends: 6}, [
        :start,
        {:header, 1, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 3, failed("a", :retry)}
      ])

    assert List.last(commands) == [{:finish, {:error, {:piece, {21, 30}}, totals(3)}}]
  end

  test "an opening header retry and a move both fit the allowance" do
    plan = %{@plan | providers: ["a", "b", "c"]}

    {_state, commands} =
      run(plan, [
        :start,
        {:header, 1, :no_block, 1},
        {:header, 3, {:ok, "h"}, 1},
        {:piece, 2, ok("a")},
        {:piece, 4, ok("b")},
        {:header, 5, {:ok, "moved"}, 1},
        {:piece, 6, ok("a")},
        {:header, 7, {:ok, "moved"}, 1},
        {:piece, 8, ok("c")},
        {:header, 9, {:ok, "moved"}, 1},
        {:join, :ok}
      ])

    assert Enum.at(commands, 5) == [{:discard, 4}, {:header, 7, "c"}]
    assert Enum.at(commands, 8) == [{:header, 9, "c"}]

    assert List.last(commands) == [
             {:finish, {:served, %{sources: ["a", "a", "c"], comparison: :compared}, totals(9)}}
           ]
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
