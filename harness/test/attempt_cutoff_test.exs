defmodule Lasso.Test.Harness.AttemptCutoffTest do
  @moduledoc """
  The absolute cutoff each send's attempt owner receives. A send given all the time left keeps
  the request's own deadline to the microsecond; a send given a share ends that many whole
  milliseconds after its reservation.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Tenant}

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}

  @moduletag :harness
  @moduletag feature: ["core-failover-1"]
  @read "eth_getBalance"
  @read_params ["0x1111111111111111111111111111111111111111", "latest"]
  @send "eth_sendRawTransaction"
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"
  @hash "0x" <> String.duplicate("ab", 32)
  @unavailable {:status, 503, [], "<html>unavailable</html>"}

  test "each send's attempt cutoff follows its share of the time left" do
    rows = [
      {"a lone read", @read, @read_params, [{:answer, "0x1"}], [:exact]},
      {"a read after a failed first send", @read, @read_params, [@unavailable, {:answer, "0x1"}],
       [:share, :exact]},
      {"a second read send with a fallback left", @read, @read_params,
       [@unavailable, {:answer, "0x1"}, {:answer, "0x1"}], [:share, :exact]},
      {"a lone raw transaction", @send, [@raw], [{:answer, @hash}], [:share]},
      {"a raw transaction after a failed first send", @send, [@raw],
       [{:status, 429, [], "Too Many Requests"}, {:answer, @hash}], [:share, :share]},
      {"an unknown method with a fallback", "vendor_lookup", [],
       [{:answer, "0x1"}, {:answer, "0x1"}], [:exact]}
    ]

    for {name, method, params, replies, expected} <- rows do
      names = Enum.map(1..length(replies), &"cutoff-#{&1}")

      with_upstreams(names, fn fleets, tenant ->
        Enum.zip_with(fleets, replies, &Fleet.script(&1, method, [], &2))

        started_us = System.monotonic_time(:microsecond)
        deadline_us = started_us + 2_000_000 + 517
        scope = ExecutionScope.local(self(), deadline_us)

        {result, cutoffs} =
          owner_cutoffs(fn ->
            RequestPipeline.execute_owned(scope, 31_337, method, params, options(tenant))
          end)

        returned_us = System.monotonic_time(:microsecond)
        assert {:ok, %Success{} = response, _ctx} = result, name
        Capacity.release(response, :test_complete)

        assert length(cutoffs) == length(expected), "#{name}: #{inspect(cutoffs)}"

        for {cutoff, kind} <- Enum.zip(cutoffs, expected) do
          assert cutoff_kind(cutoff, deadline_us, started_us, returned_us) == kind,
                 "#{name}: cutoff #{cutoff - started_us} us after start, " <>
                   "request deadline #{deadline_us - started_us} us"
        end
      end)
    end
  end

  # A share is 60 percent of the whole milliseconds left at a reservation made while the
  # request ran, and never less than 25.
  defp cutoff_kind(deadline_us, deadline_us, _started_us, _returned_us), do: :exact

  defp cutoff_kind(cutoff_us, deadline_us, started_us, returned_us) do
    share? =
      Enum.any?(25..div(deadline_us - started_us, 1_000), fn share_ms ->
        reserved_us = cutoff_us - share_ms * 1_000
        left_ms = div(deadline_us - reserved_us, 1_000)

        reserved_us in started_us..returned_us and
          share_ms == max(25, div(left_ms * 60, 100)) and share_ms < left_ms
      end)

    if share?, do: :share, else: {:other, cutoff_us - started_us}
  end

  defp owner_cutoffs(fun) do
    collector = spawn_link(&collect/0)
    session = :trace.session_create(:attempt_cutoffs, collector, [])

    try do
      Code.ensure_loaded!(RequestOwner)
      1 = :trace.function(session, {RequestOwner, :execute, 4}, true, [])
      1 = :trace.process(session, self(), true, [:call])
      result = fun.()
      :trace.process(session, self(), false, [:call])
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}, 1_000
      send(collector, {:report, self()})
      assert_receive {:cutoffs, cutoffs}, 1_000
      {result, cutoffs}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect(cutoffs \\ []) do
    receive do
      {:trace, _pid, :call, {RequestOwner, :execute, [_identity, deadline_us | _]}} ->
        collect([deadline_us | cutoffs])

      {:report, observer} ->
        send(observer, {:cutoffs, Enum.reverse(cutoffs)})
    end
  end

  defp with_upstreams(names, fun) do
    fleets = Enum.map(names, &Fleet.start!(self(), &1))

    try do
      tenant = Tenant.open!(fleets)

      try do
        fun.(fleets, tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp options(tenant),
    do: %RequestOptions{
      profile: tenant.profile,
      strategy: :priority,
      transport: :http,
      timeout_ms: 5_000
    }
end
