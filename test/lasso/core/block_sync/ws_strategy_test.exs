defmodule Lasso.BlockSync.Strategies.WsStrategyTest do
  use ExUnit.Case, async: true

  alias Lasso.BlockSync.Strategies.WsStrategy

  test "rounding never changes the date of a head" do
    received_at_ms = System.monotonic_time(:millisecond)
    state = %WsStrategy{chain_id: 1, instance_id: "feed", parent: self(), status: :active}

    {_state, errors} =
      Enum.reduce(1..20_000, {state, []}, fn height, {state, errors} ->
        head = %{"number" => "0x" <> Integer.to_string(height, 16), "hash" => "0x#{height}"}

        offset_ms = System.time_offset(:millisecond)
        state = WsStrategy.handle_new_head(state, head, received_at_ms)
        offset_moved? = System.time_offset(:millisecond) != offset_ms

        assert_received {:head_observation, observation}
        error_ms = observation.observed_at_ms - received_at_ms - offset_ms

        # The VM may correct its clock while a head is being dated.
        {state, if(offset_moved?, do: errors, else: [error_ms | errors])}
      end)

    assert Enum.uniq(errors) == [0]
  end
end
