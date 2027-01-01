defmodule Lasso.BlockSync.Strategies.WsStrategyTest do
  use ExUnit.Case, async: true

  alias Lasso.BlockSync.Strategies.WsStrategy

  test "heads that arrive together are never dated out of order" do
    received_at_ms = System.monotonic_time(:millisecond)
    state = %WsStrategy{chain_id: 1, instance_id: "feed", parent: self(), status: :active}

    Enum.reduce(1..20_000, state, fn height, state ->
      head = %{"number" => "0x" <> Integer.to_string(height, 16), "hash" => "0x#{height}"}
      WsStrategy.handle_new_head(state, head, received_at_ms)
    end)

    times =
      for _ <- 1..20_000 do
        assert_received {:head_observation, observation}
        observation.observed_at_ms
      end

    assert [_one_time] = Enum.uniq(times)
  end
end
