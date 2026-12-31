defmodule Lasso.Test.Harness.AttemptCutoffTest do
  @moduledoc """
  The absolute cutoff each send's attempt carries to the HTTP adapter. A send given all the
  time left keeps the request's own deadline to the microsecond; a send given a share ends
  that many whole milliseconds after its reservation, which comes just before the adapter is
  entered.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Tenant}

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.Transport.HTTP.Client, as: HttpClient

  @moduletag :harness
  @moduletag feature: ["core-failover-1"]
  @read "eth_getBalance"
  @read_params ["0x1111111111111111111111111111111111111111", "latest"]
  @send "eth_sendRawTransaction"
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"
  @hash "0x" <> String.duplicate("ab", 32)
  @unavailable {:status, 503, [], "<html>unavailable</html>"}
  # How long before entering the adapter a send may have reserved its share.
  @reservation_slack_us 250_000
  # A budget whose 1 percent exceeds that slack, so no reservation inside it makes a share of
  # 59 or 61 percent read as 60.
  @budget_us 30_000_000

  defmodule CutoffAdapter do
    @moduledoc false
    # The default adapter, telling the test the cutoff each send carries and when it entered.
    @finch Lasso.RPC.Transport.HTTP.Client.Finch

    def observe(pid), do: :persistent_term.put(__MODULE__, pid)
    def clear, do: :persistent_term.erase(__MODULE__)

    defdelegate deferred_dispatch?, to: @finch
    defdelegate prepare_provider(config), to: @finch

    def request(config, method, params, opts) do
      entered(opts)
      @finch.request(config, method, params, opts)
    end

    def request_prepared(config, prepared, opts) do
      entered(opts)
      @finch.request_prepared(config, prepared, opts)
    end

    defp entered(opts) do
      entered_us = System.monotonic_time(:microsecond)
      %{deadline_us: cutoff_us} = Keyword.fetch!(opts, :attempt_dispatch)
      send(:persistent_term.get(__MODULE__), {:send, entered_us, cutoff_us})
    end
  end

  setup do
    client = Application.get_env(:lasso, :http_client)
    CutoffAdapter.observe(self())
    Application.put_env(:lasso, :http_client, CutoffAdapter)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client || HttpClient.Finch)
      CutoffAdapter.clear()
    end)
  end

  test "each send's attempt cutoff follows its share of the time left" do
    rows = [
      {"a lone read", @read, @read_params, [{:answer, "0x1"}], [:exact]},
      {"a read after a failed first send", @read, @read_params, [@unavailable, {:answer, "0x1"}],
       [:share, :exact]},
      {"a second read send with a fallback left", @read, @read_params,
       [@unavailable, {:answer, "0x1"}, {:answer, "0x1"}], [:share, :share]},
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
        deadline_us = started_us + @budget_us + 517
        scope = ExecutionScope.local(self(), deadline_us)

        result = RequestPipeline.execute_owned(scope, 31_337, method, params, options(tenant))
        sends = sends()

        assert {:ok, %Success{} = response, _ctx} = result, name
        Capacity.release(response, :test_complete)

        assert length(sends) == length(expected), "#{name}: #{inspect(sends)}"

        for {{entered_us, cutoff_us}, kind} <- Enum.zip(sends, expected) do
          assert cutoff_kind(cutoff_us, entered_us, deadline_us) == kind,
                 "#{name}: cutoff #{cutoff_us - entered_us} us after the adapter was entered, " <>
                   "request deadline #{deadline_us - entered_us} us after it"
        end
      end)
    end
  end

  # Any time the first send takes leaves 60 ms or less of the 61, and a 60 percent share of
  # that would leave less than the 25 ms a third send needs. The second needs 38 ms, more than its
  # share would be. A busy machine can use up a read's time before its second send, so the read
  # repeats until one is answered.
  test "a second read send gets all the time left when too little would remain for a third" do
    with_upstreams(["cutoff-1", "cutoff-2", "cutoff-3"], fn [first, second, third], tenant ->
      Fleet.script(first, @read, [], {:error, -32_000, "header not found"})
      Fleet.script(second, @read, [], {:after, 38, {:answer, "0x2"}})
      Fleet.script(third, @read, [], {:respond, fn _ -> {:hold, make_ref()} end})

      assert Enum.any?(1..40, fn _ ->
               deadline_us = System.monotonic_time(:microsecond) + 61_000
               scope = ExecutionScope.local(self(), deadline_us)

               result =
                 RequestPipeline.execute_owned(
                   scope,
                   31_337,
                   @read,
                   @read_params,
                   options(tenant)
                 )

               for {_entered_us, cutoff_us} <- Enum.drop(sends(), 1),
                   do: assert(cutoff_us == deadline_us)

               with {:ok, %Success{} = response, _ctx} <- result do
                 Capacity.release(response, :test_complete)
                 true
               else
                 _late -> false
               end
             end)
    end)
  end

  # A share is 60 percent of the whole milliseconds left at the send's reservation, and never
  # less than 25, counted from the reservation's exact microsecond. The reservation is not
  # visible here, so a share is a cutoff that some reservation shortly before entering the
  # adapter would give exactly.
  defp cutoff_kind(deadline_us, _entered_us, deadline_us), do: :exact

  defp cutoff_kind(cutoff_us, entered_us, deadline_us) do
    first_ms = max(25, ceil_div(cutoff_us - entered_us, 1_000))
    last_ms = div(cutoff_us - entered_us + @reservation_slack_us, 1_000)

    if Enum.any?(first_ms..last_ms//1, &share?(&1, cutoff_us - &1 * 1_000, deadline_us)),
      do: :share,
      else: {:other, cutoff_us - entered_us}
  end

  defp share?(share_ms, reserved_us, deadline_us) do
    left_ms = div(deadline_us - reserved_us, 1_000)
    share_ms == max(25, div(left_ms * 60, 100)) and share_ms < left_ms
  end

  defp ceil_div(a, b), do: div(a + b - 1, b)

  defp sends(acc \\ []) do
    receive do
      {:send, entered_us, cutoff_us} -> sends([{entered_us, cutoff_us} | acc])
    after
      100 -> Enum.reverse(acc)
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
      timeout_ms: 2 * div(@budget_us, 1_000)
    }
end
