defmodule LassoCore.QuorumPeerVectorsTest do
  @moduledoc """
  Which candidates `LassoCore.Engine.Quorum.eligible?/2` admits as the peer of the lane's
  first candidate, and what `Quorum.report/1` says about the differing blocks.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Engine.Quorum

  @lane %{provider: "a", operator: {:host, "a.example"}, transport: :http, budget: :none}
  @peer %{provider: "b", operator: {:host, "b.example"}, transport: :http, budget: :none}

  test "a candidate is the peer only when every rule admits it" do
    for {change, eligible?} <- [
          {%{}, true},
          {%{provider: "a"}, false},
          {%{operator: {:host, "a.example"}}, false},
          {%{operator: nil}, false},
          {%{operator: :unknown}, false},
          {%{transport: :ws}, false},
          {%{budget: :declared}, false}
        ] do
      assert Quorum.eligible?(@lane, Map.merge(@peer, change)) == eligible?, inspect(change)
    end
  end

  test "a lane of unknown operator has no peer" do
    for operator <- [nil, :unknown] do
      refute Quorum.eligible?(%{@lane | operator: operator}, @peer)
    end
  end

  test "the report pairs each differing block with the proof's verdict on each side" do
    differ = {:differ, [{7, :content}, {9, {:only, :a}}], :none}

    for {proof, report} <- [
          {:none, [{7, :content, {:unasked, :unasked}}, {9, {:only, :a}, {:unasked, :unasked}}]},
          {{:done, [{9, {:only, :a}}], [:matched], [:contradicted],
            %{
              a: %{missing: [], reached: [], forked: [], bound: [], corroborated: []},
              b: %{missing: [], reached: [], forked: [], bound: [], corroborated: []},
              third: []
            }},
           [{7, :content, {:unasked, :unasked}}, {9, {:only, :a}, {:matched, :contradicted}}]}
        ] do
      assert Quorum.report(%{compared: differ, proof: proof}) == report
    end

    assert Quorum.report(%{compared: :agree, proof: :none}) == []
  end
end
