defmodule Lasso.Harness.HeadPollQuotaBackoffTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-8"]
  @moduletag timeout: 120_000

  # Longer than the one-second Retry-After, so the route's release and its next
  # poll are separate events.
  @interval_ms 3_000
  @throttled {:status, 429, [{"retry-after", "1"}],
              %{error: %{code: 429, message: "Too many requests"}}}
  @spent {:status, 429, [{"retry-after", "1"}],
          %{
            error: %{
              code: 429,
              message:
                "Monthly capacity limit exceeded. Upgrade your scaling policy for continued service."
            }
          }}

  test "an HTTP 429 naming exhausted monthly capacity spaces head polls further apart each time" do
    unique = Lasso.Test.Harness.Unique.integer()

    [quota, throttle, backup] =
      fleets =
      for name <- ["poll-quota-429", "poll-throttle-429", "poll-backup"],
          do: Fleet.start!(self(), "#{name}-#{unique}")

    # The backup answers each round after the throttled route, so its head is the newest
    # observation in every run.
    Fleet.pace(backup, 20)

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => @interval_ms}},
          providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
        )

      try do
        # Both routes answer their next poll with an HTTP 429 and a one-second
        # Retry-After. The quota route keeps refusing polls and reads; the throttle
        # refuses once, and its answer is held so its cooldown can be timed from the
        # moment it is sent.
        token = make_ref()

        Fleet.script(quota, "eth_blockNumber", [@spent], @spent)
        Fleet.script(quota, "eth_getBalance", [], @spent)

        Fleet.script(throttle, "eth_blockNumber", [{:hold, token}], {:answer, "0x3e8"})

        quota_pid = quota.pid
        throttle_pid = throttle.pid

        assert_receive {:fleet, ^quota_pid,
                        %{request: %{"method" => "eth_blockNumber"}, action: {:status, 429, _, _}}},
                       @interval_ms + 1_000

        quota_at = System.monotonic_time(:millisecond)

        assert_receive {:fleet, ^throttle_pid, %{action: {:hold, ^token}}}, @interval_ms + 1_000
        sent_at = System.monotonic_time(:millisecond)
        quota_polls = polls(quota)
        throttle_polls = polls(throttle)
        :ok = Fleet.release(throttle, token, @throttled)

        # With the quota route held, reads skip to the backup while the throttle is held
        # and return to the throttle once its cooldown ends; a late observer only
        # lengthens the measurement.
        Settle.at("throttled route held", sent_at + 200, fn ->
          if answered_by(tenant, fleets) == backup.name, do: {:ok, :held}
        end)

        Settle.at(
          "throttled route released",
          sent_at + 1_300,
          fn -> if answered_by(tenant, fleets) == throttle.name, do: {:ok, :released} end,
          10_000
        )

        # A transient throttle holds its route for the upstream's one-second hint.
        assert System.monotonic_time(:millisecond) - sent_at < 1_500
        assert polls(throttle) == throttle_polls

        # Once its cooldown ends the released route keeps its ordinary cadence, polled
        # in the same rounds as the backup.
        Settle.await("throttled route polled in every round the backup was", fn ->
          if polls(throttle) > throttle_polls and polls(throttle) == polls(backup),
            do: {:ok, :paced}
        end)

        # Each refusal doubles the quota route's rest, so in its last ten seconds it takes
        # at most one poll where the three-second cadence would take three or four, and it
        # still serves no read.
        wait_until(quota_at + 21_000)
        early_polls = polls(quota)
        assert early_polls - quota_polls <= 5
        wait_until(quota_at + 31_000)
        assert polls(quota) - early_polls <= 1
        assert answered_by(tenant, fleets) == throttle.name
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp wait_until(deadline_ms) do
    receive do
    after
      max(0, deadline_ms - System.monotonic_time(:millisecond)) -> :ok
    end
  end

  defp polls(fleet),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == "eth_blockNumber"))

  defp answered_by(tenant, fleets), do: tenant |> read(fleets) |> List.last()

  defp read(tenant, fleets) do
    params = [
      "0x" <>
        (Lasso.Test.Harness.Unique.integer()
         |> Integer.to_string(16)
         |> String.pad_leading(40, "0")),
      "latest"
    ]

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    assert %{status: 200, body: %{"result" => "0x10"}} = response
    Enum.map(sends, & &1.fleet)
  end
end
