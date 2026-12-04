defmodule Lasso.Test.Harness.AttemptCutoffTest do
  @moduledoc """
  The absolute cutoff each send's attempt owner receives. A send given all the time left keeps
  the request's own deadline to the microsecond; a send given a share ends that many whole
  milliseconds after its reservation.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Tenant}

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.RPC.{ExecutionEnvelope, RequestContext, RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}

  @machine LassoCore.Request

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

        {result, sends} =
          owner_cutoffs(fn ->
            RequestPipeline.execute_owned(scope, 31_337, method, params, options(tenant))
          end)

        assert {:ok, %Success{} = response, _ctx} = result, name
        Capacity.release(response, :test_complete)

        assert length(sends) == length(expected), "#{name}: #{inspect(sends)}"

        for {{reserved_us, cutoff_us}, kind} <- Enum.zip(sends, expected) do
          assert cutoff_kind(cutoff_us, reserved_us, deadline_us) == kind,
                 "#{name}: cutoff #{cutoff_us - reserved_us} us after reservation, " <>
                   "request deadline #{deadline_us - reserved_us} us after it"
        end
      end)
    end
  end

  # A share is 60 percent of the whole milliseconds left at the send's reservation, and never
  # less than 25, counted from the reservation's exact microsecond.
  defp cutoff_kind(deadline_us, _reserved_us, deadline_us), do: :exact

  defp cutoff_kind(cutoff_us, reserved_us, deadline_us) do
    left_ms = div(deadline_us - reserved_us, 1_000)
    share_ms = max(25, div(left_ms * 60, 100))

    if share_ms < left_ms and cutoff_us == reserved_us + share_ms * 1_000,
      do: :share,
      else: {:other, cutoff_us - reserved_us}
  end

  # Each send as {reservation time, owner cutoff}, read from the reservation's own clock
  # reading and the cutoff its attempt owner receives. A build whose request machine reserves
  # the send passes it the time since the request's start, which the shell reads from the
  # request context.
  defp owner_cutoffs(fun) do
    collector = spawn_link(&collect/0)
    session = :trace.session_create(:attempt_cutoffs, collector, [])

    try do
      Code.ensure_loaded!(RequestOwner)
      Code.ensure_loaded!(ExecutionEnvelope)
      trace_reservations(session)
      1 = :trace.function(session, {RequestOwner, :execute, 4}, true, [])
      1 = :trace.process(session, self(), true, [:call])
      result = fun.()
      :trace.process(session, self(), false, [:call])
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}, 1_000
      send(collector, {:report, self()})
      assert_receive {:events, events}, 1_000
      {result, sends(events)}
    after
      :trace.session_destroy(session)
    end
  end

  defp trace_reservations(session) do
    if Code.ensure_loaded?(@machine) do
      reservation = [{[:_, {:reservation, :_, :_, :_}], [], []}]
      1 = :trace.function(session, {@machine, :step, 2}, reservation, [])
      1 = :trace.function(session, {RequestContext, :since_start_us, 1}, true, [])
    else
      1 = :trace.function(session, {ExecutionEnvelope, :reserve_dispatch, 5}, true, [])
    end
  end

  defp sends([]), do: []

  defp sends([{:reserved, reserved_us}, {:cutoff, cutoff_us} | rest]),
    do: [{reserved_us, cutoff_us} | sends(rest)]

  defp sends(events), do: flunk("unpaired reservation and cutoff: #{inspect(events)}")

  defp collect(events \\ [], started_us \\ nil) do
    receive do
      {:trace, _pid, :call,
       {ExecutionEnvelope, :reserve_dispatch, [_envelope, _instance, _transport, reserved_us, _]}} ->
        collect([{:reserved, reserved_us} | events], started_us)

      {:trace, _pid, :call, {RequestContext, :since_start_us, [ctx]}} ->
        collect(events, ctx.started_at_us)

      {:trace, _pid, :call, {@machine, :step, [_request, {:reservation, _, since_start_us, _}]}} ->
        collect([{:reserved, started_us + since_start_us} | events], started_us)

      {:trace, _pid, :call, {RequestOwner, :execute, [_identity, cutoff_us | _]}} ->
        collect([{:cutoff, cutoff_us} | events], started_us)

      {:report, observer} ->
        send(observer, {:events, Enum.reverse(events)})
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
