defmodule Lasso.RPC.LocalHeadHoldTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.JSONRPC.Quantity
  alias Lasso.RPC.{Observability, RequestOptions, RequestPipeline, Response}
  alias Lasso.Testing.ChainHelper

  @moduletag timeout: 120_000
  @base 100

  setup %{chain: chain} do
    on_exit(fn ->
      :ets.delete(:lasso_accepted_heads, {"public", chain})
      :ets.delete(:lasso_recovered_heads, {"public", chain})
    end)

    :ok
  end

  test "a 2 s chain answers inside the slot, asks outside it, and ignores its configured block time",
       %{chain: chain} do
    :ok = ChainHelper.put_chain("public", chain, %{head_policy: "local", block_time_ms: 12_000})
    schedule = schedule(2_000, 10_000)
    start(schedule, [{"a", 50}, {"b", 150}, {"c", 300}])

    results = for _ <- 1..(16 * 24), do: timed_read(chain, schedule)
    {warmup, steady} = Enum.split(results, 16 * 8)
    held = Enum.filter(steady, & &1.held?)

    assert Enum.all?(results, &(&1.answer > &1.best - 2))
    assert Enum.all?(Enum.zip(results, tl(results)), fn {a, b} -> b.answer >= a.answer end)
    assert length(held) * 2 >= length(steady), "held #{length(held)} of #{length(steady)}"
    assert Enum.all?(held, &(&1.meta.source == "lasso_head" and &1.meta.block_age_ms < 1_750))
    assert Enum.all?(held, &(&1.meta.voters >= 2))
    assert length(Enum.filter(warmup ++ steady, &(not &1.held?))) > 0

    report("2 s chain, configured 12 s, 16/s for 24 s", results)

    flush()
    {:ok, response, _ctx} = request(chain, provider_override: "a")
    assert_received {:head_request, "a", ["latest", false]}
    assert {:ok, _} = Response.Success.decode_result(response)
  end

  test "a 12 s chain holds once four headers sit one slot apart", %{chain: chain} do
    :ok = ChainHelper.put_chain("public", chain, %{head_policy: "local", block_time_ms: 2_000})
    schedule = schedule(12_000, 40_000)
    into_slot = rem(System.system_time(:millisecond) - schedule.t0, schedule.slot)
    Process.sleep(schedule.slot - into_slot + 400)

    for catch_up <- [36_000, 24_000, 12_000] do
      start(schedule, [{"a", catch_up}, {"b", catch_up}, {"c", catch_up}])
      assert {:ok, _, ctx} = request(chain)
      refute ctx.head_policy.evidence[:source]
    end

    start(schedule, [{"a", 50}, {"b", 150}, {"c", 300}])
    for _ <- 1..6, do: assert({:ok, _, _} = request(chain))
    results = for _ <- 1..32, do: timed_read(chain, schedule)

    assert Enum.count(results, & &1.held?) >= 24
    assert Enum.all?(results, &(&1.answer >= &1.best))
  end

  test "200 ms blocks with whole-second timestamps never hold", %{chain: chain} do
    :ok = ChainHelper.put_chain("public", chain, %{head_policy: "local", block_time_ms: 2_000})
    schedule = schedule(200, 5_000, coarse: true)
    start(schedule, [{"a", 20}, {"b", 60}, {"c", 120}])

    results = for _ <- 1..(16 * 6), do: timed_read(chain, schedule)
    assert Enum.count(results, & &1.held?) == 0
  end

  test "one provider's headers alone never start it", %{chain: chain} do
    :ok = ChainHelper.put_chain("public", chain, %{head_policy: "local", block_time_ms: 2_000})
    schedule = schedule(2_000, 10_000)
    start(schedule, [{"a", 50}, {"b", 150}, {"c", 300}])

    results = for _ <- 1..(16 * 10), do: timed_read(chain, schedule, strategy: :priority)
    assert Enum.count(results, & &1.held?) == 0
  end

  defp schedule(slot, history, opts \\ []) do
    now = System.system_time(:millisecond)
    %{slot: slot, t0: div(now - history, 1_000) * 1_000, coarse: opts[:coarse] || false}
  end

  defp index(schedule, at), do: div(at - schedule.t0, schedule.slot)

  defp header(schedule, k) do
    produced = schedule.t0 + k * schedule.slot

    %{
      "number" => Quantity.encode(@base + k),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(@base + k, 16), 64, "0"),
      "timestamp" => Quantity.encode(div(produced, 1_000))
    }
  end

  defp start(schedule, providers) do
    if Process.get(:providers_started) != true do
      setup_providers(
        for {id, _} <- providers, do: %{id: id, priority: priority(id), behavior: :healthy}
      )

      Process.put(:providers_started, true)
    end

    observer = self()

    for {id, lag} <- providers do
      behavior =
        {:conditional,
         fn method, params, _ ->
           k = index(schedule, System.system_time(:millisecond) - lag)

           case {method, params} do
             {"eth_getBlockByNumber", ["latest", _]} ->
               send(observer, {:head_request, id, params})
               {:ok, header(schedule, k)}

             {"eth_getBlockByNumber", [target, _]} ->
               send(observer, {:head_request, id, params})
               {:ok, height} = Quantity.decode(target)
               {:ok, if(height - @base <= k, do: header(schedule, height - @base))}

             {"eth_blockNumber", []} ->
               {:ok, Quantity.encode(@base + k)}

             _ ->
               Lasso.Testing.MockProviderBehavior.execute_behavior(:healthy, method, params, %{})
           end
         end}

      [{pid, _}] = Registry.lookup(Lasso.Registry, {:http_provider, id})
      :sys.replace_state(pid, &%{&1 | behavior: behavior})
    end
  end

  defp priority("a"), do: 1
  defp priority("b"), do: 2
  defp priority("c"), do: 3

  defp timed_read(chain, schedule, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    flush()
    {:ok, response, ctx} = request(chain, opts)
    {:ok, number} = Response.Success.decode_result(response)
    {:ok, answer} = Quantity.decode(number)
    asked? = flush() > 0
    best = @base + index(schedule, System.system_time(:millisecond))
    meta = Observability.build_client_metadata(ctx).head_policy
    Process.sleep(max(0, 62 - (System.monotonic_time(:millisecond) - started)))
    %{answer: answer, best: best, held?: not asked?, meta: meta}
  end

  defp report(name, results) do
    if path = System.get_env("LOCAL_HEAD_PIPELINE_OUT") do
      held = Enum.count(results, & &1.held?)
      old_b = Enum.count(results, &(&1.answer == &1.best - 1))
      line = "#{name}: #{length(results)} reads, #{held} held, #{old_b} one block behind\n"
      File.write!(path, line, [:append])
    end
  end

  defp flush(count \\ 0) do
    receive do
      {:head_request, _, _} -> flush(count + 1)
    after
      0 -> count
    end
  end

  defp request(chain, opts \\ []) do
    RequestPipeline.execute_via_channels(chain, "eth_blockNumber", [], %RequestOptions{
      profile: "public",
      strategy: Keyword.get(opts, :strategy, :load_balanced),
      provider_override: opts[:provider_override],
      transport: :http,
      timeout_ms: 1_000,
      jsonrpc_id: "client-id",
      jsonrpc_id_present?: true
    })
  end
end
