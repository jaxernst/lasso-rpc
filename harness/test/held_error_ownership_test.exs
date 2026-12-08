defmodule Lasso.Harness.HeldErrorOwnershipTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.{RequestOptions, RequestPipeline, Response}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @logs [%{"fromBlock" => "0x1", "toBlock" => "latest"}]
  @large_bytes 1_000_000
  @balance ["0x1111111111111111111111111111111111111111", "latest"]
  @invalid_first [
    providers: %{
      "lease-first" => %{
        "capabilities" => %{
          "error_rules" => [
            %{
              "code" => -32_000,
              "message_contains" => "opaque first fault",
              "category" => "invalid_params"
            }
          ]
        }
      }
    }
  ]

  @tag feature: ["core-failover-10"]
  test "a WebSocket log read serves range advice over a retained later error and releases both" do
    with_routes([], fn first, last, tenant ->
      Fleet.script(first, "eth_getLogs", [], {:error, -32_000, "block range too large"})

      Fleet.script(
        last,
        "eth_getLogs",
        [],
        {:error, -32_000, "internal error", %{"details" => "last"}}
      )

      check_socket_ownership(tenant, "eth_getLogs", @logs, -32_005)

      for fleet <- [first, last],
          do:
            assert(
              [_] = Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == "eth_getLogs"))
            )
    end)
  end

  @tag feature: ["core-failover-10"]
  test "serving an earlier plain-read error leaves no response charged" do
    with_shared_plain_faults(fn tenant ->
      baseline = UpstreamAdmission.stats().response_bytes
      opts = %RequestOptions{profile: tenant.profile, strategy: :priority, timeout_ms: 10_000}

      assert {:error, %{code: -32_000, message: "opaque first fault"}, _ctx} =
               RequestPipeline.execute_via_channels(31_337, "eth_getBalance", @balance, opts)

      assert UpstreamAdmission.stats().response_bytes == baseline
    end)
  end

  @tag feature: ["core-failover-10"]
  test "serving an earlier plain-read error releases the last response with the socket still open" do
    with_shared_plain_faults(fn tenant ->
      check_socket_ownership(tenant, "eth_getBalance", @balance, -32_000, "opaque first fault")
    end)
  end

  @tag feature: ["core-failover-10"]
  test "a held range error drops the original body before a blocked fallback completes" do
    with_routes([], fn first, last, tenant ->
      Fleet.script(
        first,
        "eth_getLogs",
        [],
        {:error, -32_000, "block range too large",
         %{"details" => String.duplicate("x", @large_bytes)}}
      )

      Fleet.script(last, "eth_getLogs", [{:hold, :slow_fallback}])
      baseline = UpstreamAdmission.stats().response_bytes
      last_pid = last.pid
      opts = %RequestOptions{profile: tenant.profile, strategy: :priority, timeout_ms: 10_000}

      task =
        Task.async(fn ->
          RequestPipeline.execute_via_channels(31_337, "eth_getLogs", @logs, opts)
        end)

      try do
        assert_receive {:fleet, ^last_pid, %{action: {:hold, :slow_fallback}}}, 3_000
        assert UpstreamAdmission.stats().response_bytes == baseline
        assert :erlang.garbage_collect(task.pid)
        assert {:binary, binaries} = Process.info(task.pid, :binary)
        refute Enum.any?(binaries, fn {_, size, _} -> size >= @large_bytes end)

        Fleet.release(last, :slow_fallback, {:answer, []})
        assert {:ok, response, _ctx} = Task.await(task)
        assert :ok = Response.Capacity.release(response, :test_consumed)
      after
        Task.shutdown(task, :brutal_kill)
      end
    end)
  end

  defp with_shared_plain_faults(run) do
    with_routes(@invalid_first, fn first, last, tenant ->
      shared = Tenant.open!([first, last])

      try do
        Fleet.script(first, "eth_getBalance", [], {:error, -32_000, "opaque first fault"})

        Fleet.script(
          last,
          "eth_getBalance",
          [],
          {:error, -32_000, "internal error", %{"details" => "last"}}
        )

        run.(tenant)

        for fleet <- [first, last],
            do:
              assert(
                [_] = Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == "eth_getBalance"))
              )
      after
        Tenant.close!(shared)
      end
    end)
  end

  defp check_socket_ownership(tenant, method, params, code, message \\ nil) do
    url =
      tenant.rpc_url |> String.replace("http://", "ws://") |> String.replace("/rpc/", "/ws/rpc/")

    wire = Rpc.wire!(url)
    ref = wire.reference
    baseline = UpstreamAdmission.stats().response_bytes

    try do
      Rpc.send!(wire, method, params)
      assert_receive {:rpc_frame, ^ref, {:text, response}}, 5_000
      assert %{"error" => %{"code" => ^code} = error} = Jason.decode!(response)
      if message, do: assert(error["message"] == message)

      Settle.await(
        "response bytes return to baseline before socket close",
        fn ->
          actual = UpstreamAdmission.stats().response_bytes

          if actual == baseline,
            do: {:ok, actual},
            else: {:error, %{baseline: baseline, actual: actual}}
        end,
        1_000
      )
    after
      Rpc.close!(wire)
    end
  end

  defp with_routes(opts, run) do
    first = Fleet.start!(self(), "lease-first")
    last = Fleet.start!(self(), "lease-last")

    try do
      tenant = Tenant.open!([first, last], opts)

      try do
        run.(first, last, tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(last)
      Fleet.stop(first)
    end
  end
end
