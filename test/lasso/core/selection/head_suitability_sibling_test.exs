defmodule Lasso.RPC.Selection.HeadSuitabilitySiblingTest do
  use ExUnit.Case, async: true

  alias Lasso.Observations.HeadCadence
  alias Lasso.RPC.Selection.HeadSuitability

  @now 100_000
  @ws {"a", :ws}
  @http {"a", :http}

  test "a route without fresh evidence of its own is judged by its instance's other transport" do
    vectors = [
      {"no own observation, fresh behind sibling", :at_head, %{@http => behind()}, @ws,
       {:against, :behind_mark}},
      {"stale own observation, fresh behind sibling", :at_head,
       %{@ws => stale(%{current() | height: 9_900}), @http => behind()}, @ws,
       {:against, :behind_mark}},
      {"at the head, a sibling below the route's own stale height lends its round lag", :at_head,
       %{@ws => stale(current()), @http => behind()}, @ws, {:against, :behind_mark}},
      {"fixed height, a sibling below the route's own stale height", {:request_height, 10_003},
       %{@ws => stale(%{current() | height: 10_002}), @http => behind()}, @ws,
       {:unknown, :observation_stale}},
      {"an HTTP route borrows its WebSocket sibling", :at_head, %{@ws => behind()}, @http,
       {:against, :behind_mark}},
      {"fresh current sibling", :at_head, %{@http => current()}, @ws, {:supports, :within_band}},
      {"own fresh observation wins over a behind sibling", :at_head,
       %{@ws => current(), @http => behind()}, @ws, {:supports, :within_band}},
      {"a stale sibling is not borrowed", :at_head, %{@http => stale(behind())}, @ws,
       {:unknown, :no_observation}},
      {"neither transport fresh", :at_head, %{@ws => stale(current()), @http => stale(behind())},
       @ws, {:unknown, :observation_stale}},
      {"another instance's evidence is not borrowed", :at_head, %{{"b", :http} => behind()}, @ws,
       {:unknown, :no_observation}},
      {"a sibling on a conflicting branch", :at_head,
       %{@http => %{current() | branch_conflict?: true}}, @ws, {:against, :branch_conflict}},
      {"fixed height, sibling short of it", {:request_height, 10_000}, %{@http => behind()}, @ws,
       {:against, :below_height}},
      {"fixed height, sibling at it", {:request_height, 10_000}, %{@http => current()}, @ws,
       {:supports, :at_or_above_height}},
      {"fixed height, own stale observation below it", {:request_height, 10_000},
       %{@ws => stale(%{behind() | height: 9_900}), @http => behind()}, @ws,
       {:against, :below_height}},
      {"fixed height already reached by its own stale observation", {:request_height, 10_000},
       %{@ws => stale(%{current() | height: 10_005}), @http => behind()}, @ws,
       {:unknown, :observation_stale}},
      {"recovery height borrows past its own stale observation", {:recovery_height, 10_000},
       %{@ws => stale(%{current() | height: 10_005}), @http => %{current() | height: 10_006}},
       @ws, {:supports, :at_or_above_height}},
      {"recovery height, a sibling below the route's own stale height",
       {:recovery_height, 10_000},
       %{@ws => stale(%{current() | height: 10_005}), @http => behind()}, @ws,
       {:unknown, :observation_stale}}
    ]

    for {name, requirement, evidence, route, expected} <- vectors do
      assert HeadSuitability.assess(capture(requirement, evidence), route) == expected, name
    end
  end

  test "a route with no fresh evidence on either transport keeps strategy order" do
    capture = capture(:at_head, %{@ws => stale(current()), @http => stale(behind())})
    assert {0, :unknown, :observation_stale} = HeadSuitability.classify(capture, @ws)

    capture = capture(:at_head, %{@http => behind()})
    assert {2, :against, :behind_mark} = HeadSuitability.classify(capture, @ws)
  end

  test "the judged observation names the transport it came from" do
    capture = capture(:at_head, %{@ws => stale(%{current() | height: 9_900}), @http => behind()})
    assert {:http, %{height: 9_950}} = HeadSuitability.judged_observation(capture, @ws)
    assert {:http, %{height: 9_950}} = HeadSuitability.judged_observation(capture, @http)

    capture = capture(:at_head, %{@ws => current(), @http => behind()})
    assert {:ws, %{height: 10_000}} = HeadSuitability.judged_observation(capture, @ws)

    capture = capture(:at_head, %{@ws => stale(current())})
    assert HeadSuitability.judged_observation(capture, @ws) == nil
  end

  test "a reached fixed height stays explained by the route's own observation" do
    capture =
      capture({:request_height, 10_000}, %{
        @ws => stale(%{current() | height: 10_005}),
        @http => behind()
      })

    assert HeadSuitability.reached?(capture, @ws)
    refute HeadSuitability.reached?(capture, @http)
  end

  defp capture(requirement, evidence) do
    %HeadSuitability{
      requirement: requirement,
      band: 2,
      cadence: HeadCadence.with_seed(nil, 12_000, @now),
      captured_at_ms: @now,
      evidence: evidence
    }
  end

  defp current, do: observation(10_000, 0)
  defp behind, do: observation(9_950, 50)

  defp observation(height, lag) do
    %{
      height: height,
      observed_at_ms: @now,
      block_hash: nil,
      fresh?: true,
      branch_conflict?: false,
      round_lag: %{lag: lag, reach: height + lag, round: 1, measured_at_ms: @now}
    }
  end

  defp stale(observation), do: %{observation | fresh?: false, round_lag: nil}
end
