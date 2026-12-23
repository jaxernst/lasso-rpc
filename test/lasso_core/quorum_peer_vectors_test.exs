defmodule LassoCore.QuorumPeerVectorsTest do
  @moduledoc """
  Which candidates `LassoCore.Engine.Quorum.eligible?/2` admits as the peer of the lane's
  first candidate.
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
          {%{transport: :ws}, false},
          {%{budget: :declared}, false}
        ] do
      assert Quorum.eligible?(@lane, Map.merge(@peer, change)) == eligible?, inspect(change)
    end
  end
end
