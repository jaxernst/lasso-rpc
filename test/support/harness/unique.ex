defmodule Lasso.Test.Harness.Unique do
  @moduledoc """
  Integers unique within a test run and the same in every run of the same test order.

  A test and the processes it starts, directly or through tasks and servers, share one
  counter. Tests are numbered in the order their first value is drawn, so with a fixed seed every run draws the same values, and a test that
  draws more or fewer values does not shift the values of the tests after it.
  """

  @table __MODULE__
  @span 100_000

  def integer do
    {ordinal, count} = sequence(:integer)
    ordinal * @span + count
  end

  @doc """
  The test's ordinal and the next count of `key` within the test, so values drawn for one key
  do not shift with how often the test drew another, such as a poll that ran once more.
  """
  def sequence(key) do
    root = root(self())
    table()

    ordinal =
      case :ets.lookup(@table, {:root, root}) do
        [{_, ordinal}] ->
          ordinal

        [] ->
          ordinal = :ets.update_counter(@table, :roots, 1, {:roots, 0})
          :ets.insert(@table, {{:root, root}, ordinal})
          ordinal
      end

    {ordinal, :ets.update_counter(@table, {:count, root, key}, 1, {{:count, root, key}, 0})}
  end

  # The process that started the chain of callers and ancestors `pid` belongs to.
  defp root(pid) do
    dictionary =
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} -> dictionary
        nil -> []
      end

    parent =
      Enum.find_value([:"$callers", :"$ancestors"], fn key ->
        dictionary |> Keyword.get(key, []) |> Enum.filter(&is_pid/1) |> List.last()
      end)

    if parent, do: root(parent), else: pid
  end

  @doc "The next count of `key` across the whole run."
  def run_count(key) do
    table()
    :ets.update_counter(@table, {:run, key}, 1, {{:run, key}, 0})
  end

  defp table do
    if :ets.whereis(@table) == :undefined do
      heir = Process.whereis(:init)
      :ets.new(@table, [:named_table, :public, :set, {:heir, heir, nil}])
    end
  rescue
    ArgumentError -> :ok
  end
end
