defmodule Lasso.Test.Differential.GateTest do
  @moduledoc """
  A gate passes only on exactly the shards it names, each compared once, under one manifest,
  between two different builds.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.Differential.{Gate, Outcomes, Recorder}

  defp summary(shard, overrides \\ %{}) do
    hits = Map.new(Recorder.required_trace_points(), &{&1, 1})
    outcomes = Map.new(Outcomes.required(), &{&1, ["a test"]})

    Map.merge(
      %{
        equal: true,
        differences: 0,
        builds: {"base", "head"},
        self: false,
        shard: shard,
        manifest: "digest",
        hits: {hits, hits},
        outcomes: {outcomes, outcomes}
      },
      overrides
    )
  end

  defp failures(summaries, expected) do
    summaries
    |> Enum.with_index()
    |> Enum.map(fn {summary, i} -> {"shard#{i}", summary} end)
    |> Gate.decide(expected)
    |> elem(1)
  end

  test "the named shards, each once, between two builds under one manifest pass" do
    assert failures([summary("a"), summary("b")], ["a", "b"]) == []
  end

  test "a missing, repeated or unexpected shard fails" do
    assert ["SHARD \"b\" is missing"] = failures([summary("a")], ["a", "b"])
    assert ["SHARD \"a\" is given more than once"] = failures([summary("a"), summary("a")], ["a"])
    assert ["SHARD \"c\" was not expected"] = failures([summary("a"), summary("c")], ["a"])
    assert ["SHARDS none given" | _] = Enum.reverse(failures([], ["a"]))
  end

  test "a self-comparison, one build on both sides, or two manifests fail" do
    assert [_] = failures([summary("a", %{self: true})], ["a"])
    assert [_] = failures([summary("a", %{builds: {"base", "base"}})], ["a"])
    assert [_] = failures([summary("a"), summary("b", %{manifest: "other"})], ["a", "b"])
    assert [_] = failures([summary("a") |> Map.delete(:self)], ["a"])
  end

  test "an unequal shard fails" do
    assert ["SHARD shard0 compared with 3 differences"] =
             failures([summary("a", %{equal: false, differences: 3})], ["a"])
  end
end
