defmodule Lasso.Harness.HeadPublicationReadsTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockPublication.{Block, Gate, Publication}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Quantity
  alias Lasso.RPC.{RequestOptions, RequestPipeline, Response}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @height 10_000
  @large_bytes 800_000
  @clients [:http, :ws, :batch]
  @head_methods ~w(eth_blockNumber eth_getBlockByNumber eth_getBlockByHash)

  @tag feature: ["core-head-policy-1"]
  test "a published head is served without a send" do
    for client <- @clients do
      world([], fn tenant, fleets ->
        publish(tenant, 101)
        cursors = cursors(fleets)

        assert %{"result" => "0x65"} = reply(tenant, client)
        assert sends(fleets, cursors) == []
      end)
    end
  end

  @tag feature: ["core-head-policy-1"]
  test "a global head policy with no publication refuses before any send" do
    for client <- @clients do
      with_members(fn ->
        world([chain: %{"head_policy" => "global"}], fn tenant, fleets ->
          cursors = cursors(fleets)

          assert %{"error" => %{"code" => -32_001, "message" => "Published block is unavailable"}} =
                   reply(tenant, client)

          assert sends(fleets, cursors) == []
        end)
      end)
    end
  end

  @tag feature: ["core-head-policy-1", "core-failover-10"]
  test "stale heads on every route end with the held head-policy error" do
    for client <- @clients do
      world([chain: %{"head_policy" => "local"}], fn tenant, fleets ->
        Enum.each(fleets, &Fleet.script(&1, "eth_getBlockByNumber", [], header(:stale)))
        cursors = cursors(fleets)

        assert %{
                 "error" => %{
                   "code" => -32_001,
                   "message" => "Head policy could not establish an eligible block"
                 }
               } = reply(tenant, client)

        assert sends(fleets, cursors) == ["lease-first", "lease-last"]
      end)
    end
  end

  @tag feature: ["core-head-policy-1", "core-failover-10"]
  test "a stale head retries onto a fresh one" do
    for client <- @clients do
      world([chain: %{"head_policy" => "local"}], fn tenant, [first, last] = fleets ->
        Fleet.script(first, "eth_getBlockByNumber", [], header(:stale))
        Fleet.script(last, "eth_getBlockByNumber", [], header(:fresh))
        cursors = cursors(fleets)

        assert %{"result" => "0x2710"} = reply(tenant, client)
        assert sends(fleets, cursors) == ["lease-first", "lease-last"]
      end)
    end
  end

  @tag feature: ["core-head-policy-1", "core-failover-10"]
  test "a publication opened during the send refuses its answer" do
    for client <- @clients do
      world([], fn tenant, [first, _last] = fleets ->
        Fleet.script(first, "eth_blockNumber", [{:hold, :publication}])
        cursors = cursors(fleets)
        pid = first.pid

        assert %{"error" => %{"code" => -32_001, "data" => %{"reason" => "publication_changing"}}} =
                 reply(tenant, client, fn ->
                   assert_receive {:fleet, ^pid, %{action: {:hold, :publication}}}, 5_000
                   publish(tenant, 101)
                   Fleet.release(first, :publication, {:answer, "0x999"})
                 end)

        assert sends(fleets, cursors) == ["lease-first"]
      end)
    end
  end

  @tag feature: ["core-head-policy-1"]
  test "stale answers on the last routes at the dispatch limit end as candidate exhaustion" do
    names = ["lease-first", "lease-middle", "lease-last"]

    world([chain: %{"head_policy" => "local"}], names, fn tenant, fleets ->
      Enum.each(fleets, &Fleet.script(&1, "eth_getBlockByNumber", [], header(:stale)))
      cursors = cursors(fleets)
      requests = Settle.listen([:lasso, :rpc, :request, :terminal])

      assert %{"error" => %{"code" => -32_001}} = reply(tenant, :http)
      {_, _, request} = Settle.event(requests, &(&1.profile == tenant.profile))
      Settle.unlisten(requests)

      assert {request.exhaustion_cause, sends(fleets, cursors)} == {:providers_exhausted, names}
    end)
  end

  @tag feature: ["core-failover-10"]
  test "a rejected stale body is dropped before the retry completes" do
    world([chain: %{"head_policy" => "local"}], fn tenant, [first, last] ->
      Fleet.script(first, "eth_getBlockByNumber", [], large_stale())
      Fleet.script(last, "eth_getBlockByNumber", [{:hold, :retry}])
      baseline = UpstreamAdmission.stats().response_bytes
      last_pid = last.pid
      opts = %RequestOptions{profile: tenant.profile, strategy: :priority, timeout_ms: 10_000}

      task =
        Task.async(fn ->
          RequestPipeline.execute_via_channels(
            31_337,
            "eth_getBlockByNumber",
            ["latest", true],
            opts
          )
        end)

      try do
        assert_receive {:fleet, ^last_pid, %{action: {:hold, :retry}}}, 5_000
        assert UpstreamAdmission.stats().response_bytes == baseline
        assert :erlang.garbage_collect(task.pid)
        assert {:binary, binaries} = Process.info(task.pid, :binary)
        refute Enum.any?(binaries, fn {_, size, _} -> size >= @large_bytes end)

        Fleet.release(last, :retry, header(:fresh))
        assert {:ok, response, _ctx} = Task.await(task)
        assert :ok = Response.Capacity.release(response, :test_consumed)
      after
        Task.shutdown(task, :brutal_kill)
      end
    end)
  end

  # Sends eth_blockNumber, runs `during` while it is in flight, and returns its reply once the
  # owner has released every response it held, with a WebSocket still open.
  defp reply(tenant, client, during \\ fn -> :ok end) do
    baseline = UpstreamAdmission.stats().response_bytes
    pending = start(tenant, client)
    during.()
    body = finish(pending)

    Settle.await(
      "response bytes return to baseline",
      fn ->
        actual = UpstreamAdmission.stats().response_bytes

        if actual == baseline,
          do: {:ok, actual},
          else: {:error, %{baseline: baseline, actual: actual}}
      end,
      1_000
    )

    close(pending)
    body
  end

  defp start(tenant, :http),
    do: {:task, Task.async(fn -> Rpc.call(tenant, "eth_blockNumber", [], id: 1).body end)}

  defp start(tenant, :batch) do
    batch = [
      %{jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: []},
      %{
        jsonrpc: "2.0",
        id: 2,
        method: "eth_getBalance",
        params: [String.duplicate("1", 40), "latest"]
      }
    ]

    {:task,
     Task.async(fn ->
       {:ok, response} =
         Finch.build(
           :post,
           tenant.rpc_url,
           [{"content-type", "application/json"}],
           Jason.encode!(batch)
         )
         |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

       response.body |> Jason.decode!() |> Enum.find(&(&1["id"] == 1))
     end)}
  end

  defp start(tenant, :ws) do
    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    Rpc.send!(wire, "eth_blockNumber", [], 1)
    {:wire, wire}
  end

  defp finish({:task, task}), do: Task.await(task, 10_000)

  defp finish({:wire, %{reference: ref}}) do
    assert_receive {:rpc_frame, ^ref, {:text, frame}}, 5_000
    Jason.decode!(frame)
  end

  defp close({:wire, wire}), do: Rpc.close!(wire)
  defp close(_pending), do: :ok

  defp header(age) do
    timestamp = if age == :fresh, do: Fleet.block_timestamp(), else: "0x1"

    {:answer,
     %{
       "number" => Quantity.encode(@height),
       "hash" => hash(@height),
       "parentHash" => hash(@height - 1),
       "timestamp" => timestamp,
       "transactions" => []
     }}
  end

  defp large_stale do
    {:answer, block} = header(:stale)
    input = "0x" <> String.duplicate("ab", div(@large_bytes, 2))
    {:answer, %{block | "transactions" => [%{"hash" => hash(1), "input" => input}]}}
  end

  defp publish(tenant, height) do
    node = Lasso.Cluster.Topology.self_node_id()
    now = System.system_time(:second)

    header = %{
      "number" => Quantity.encode(height),
      "hash" => hash(height),
      "parentHash" => hash(height - 1),
      "timestamp" => Quantity.encode(now),
      "transactions" => []
    }

    {:ok, block} = Block.decode(header, now * 1_000, 60_000)
    key = {tenant.profile, 31_337}

    {:ok, s} =
      Publication.new([node], 60_000) |> Publication.apply({:join, node, Gate.boot(), nil})

    {:ok, s} = Publication.apply(s, {:propose, node, Gate.boot(), block})

    {:ok, s} =
      Publication.apply(
        s,
        {:ready, s["epoch"], node, Gate.boot(),
         %{"block_hash" => hash(height), "anchor_hash" => nil}}
      )

    Gate.install(key, s, node)
    {:ok, s} = Publication.apply(s, {:closed, s["epoch"], node, Gate.boot()})
    Gate.install(key, s, node)
  end

  defp with_members(run) do
    prior = Application.get_env(:lasso, :block_publication)

    Application.put_env(:lasso, :block_publication,
      members: [Lasso.Cluster.Topology.self_node_id()]
    )

    try do
      run.()
    after
      if prior,
        do: Application.put_env(:lasso, :block_publication, prior),
        else: Application.delete_env(:lasso, :block_publication)
    end
  end

  defp world(opts, names \\ ["lease-first", "lease-last"], scenario) do
    fleets = Enum.map(names, &Fleet.start!(self(), &1))

    try do
      tenant = Tenant.open!(fleets, opts)

      try do
        scenario.(tenant, fleets)
      after
        :ets.delete(:lasso_block_publications, {tenant.profile, 31_337})
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp cursors(fleets), do: Enum.map(fleets, &length(Fleet.drain(&1)))

  defp sends(fleets, cursors) do
    for {fleet, cursor} <- Enum.zip(fleets, cursors),
        report <- fleet |> Fleet.drain() |> Enum.drop(cursor),
        report.request["method"] in @head_methods,
        do: fleet.name
  end

  defp hash(n), do: "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")
end
