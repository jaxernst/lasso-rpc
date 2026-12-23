defmodule Lasso.Harness.HistoricalRetentionTest do
  use ExUnit.Case, async: false
  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-11"]
  @address "0x1111111111111111111111111111111111111111"
  @head "0x2710"
  @old "0x25e4"
  # Geth's hash-scheme refusal for a state root outside its 128 retained layers.
  @pruned "missing trie node 9c2b0d3a6e5f41c7b8a9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5 (path ) state 0x9c2b0d3a6e5f41c7b8a9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5 is not available"

  test "a 300-block-old state read reaches the archive behind three pruned full nodes, then tries it first; block and log reads stay on the full nodes" do
    fleets =
      for name <- ["full-a", "full-b", "full-c", "archive"],
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    [full_a | _] = fleets
    {full_nodes, [archive]} = Enum.split(fleets, 3)

    try do
      for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, @head})
      tenant = Tenant.open!(fleets)

      try do
        observe_heads(tenant, fleets)

        for fleet <- full_nodes,
            do: Fleet.script(fleet, "eth_getBalance", [], {:error, -32_000, @pruned})

        Fleet.script(archive, "eth_getBalance", [], {:answer, "0x20"})

        hash_params = [@address, %{"blockHash" => "0x" <> String.duplicate("c", 64)}]

        {response, sends} =
          Settle.closed(
            fn ->
              Rpc.call(
                %{rpc_url: tenant.rpc_url <> "?include_meta=body"},
                "eth_getBalance",
                hash_params
              )
            end,
            fleets,
            %{method: "eth_getBalance", params: hash_params}
          )

        assert %{status: 200, body: %{"result" => "0x20", "lasso_meta" => metadata}} = response
        assert Enum.map(sends, & &1.fleet) == Enum.map(fleets, & &1.name)

        assert Enum.map(metadata["attempted_channels"], & &1["channel"]["provider_id"]) ==
                 Enum.map(fleets, & &1.name)

        # A pruned-state refusal to a past-block state read spends no dispatch, so the first
        # read walks past every full node to the archive.
        {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @old])
        assert %{status: 200, body: %{"result" => "0x20"}} = response
        assert Enum.map(sends, & &1.fleet) == Enum.map(fleets, & &1.name)

        # Repeated refusals form each full node's learned state cutoff, and later reads of
        # that state try the archive first.
        Settle.await("state reads try the archive first", fn ->
          case call(tenant, fleets, "eth_getBalance", [@address, @old]) do
            {%{body: %{"result" => "0x20"}}, [%{fleet: first}]} when first == archive.name ->
              {:ok, :learned}

            {response, sends} ->
              assert response.body["result"] == "0x20"
              Enum.map(sends, & &1.fleet)
          end
        end)

        # The cutoff belongs to the state class, not the method, so an eth_call of the same
        # past state also tries the archive first.
        for fleet <- full_nodes,
            do: Fleet.script(fleet, "eth_call", [], {:error, -32_000, @pruned})

        Fleet.script(archive, "eth_call", [], {:answer, "0x"})
        call_params = [%{"to" => @address, "data" => "0x70a08231"}, @old]
        {response, sends} = call(tenant, fleets, "eth_call", call_params)
        assert %{status: 200, body: %{"result" => "0x"}} = response
        assert Enum.map(sends, & &1.fleet) == [archive.name]

        # Blocks and logs are a different class, so they stay on the first full node.
        block = %{number: @old, hash: "0x" <> String.duplicate("c", 64), transactions: []}
        Fleet.script(full_a, "eth_getBlockByNumber", [{:answer, block}])
        {response, sends} = call(tenant, fleets, "eth_getBlockByNumber", [@old, false])
        assert %{status: 200, body: %{"result" => %{"number" => @old}}} = response
        assert Enum.map(sends, & &1.fleet) == [full_a.name]

        logs = [%{"fromBlock" => @old, "toBlock" => @old}]
        Fleet.script(full_a, "eth_getLogs", [{:answer, []}])
        {response, sends} = call(tenant, fleets, "eth_getLogs", logs)
        assert %{status: 200, body: %{"result" => []}} = response
        assert Enum.map(sends, & &1.fleet) == [full_a.name]
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  test "a gateway's code-1 refusal of old state reaches the archive behind three gateways, then tries it first" do
    fleets =
      for name <- ["gateway-a", "gateway-b", "gateway-c", "archive"],
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    {gateways, [archive]} = Enum.split(fleets, 3)

    try do
      for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, @head})
      tenant = Tenant.open!(fleets)

      try do
        observe_heads(tenant, fleets)

        # Each gateway lists the upstreams behind it whose oldest retained state is above 9700.
        for {fleet, bounds} <- Enum.zip(gateways, [[9728], [9800, 9728], [9728, 9728]]),
            do:
              Fleet.script(fleet, "eth_getBalance", [], {:error, 1, state_refusal(bounds, 9700)})

        Fleet.script(archive, "eth_getBalance", [], {:answer, "0x20"})

        {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @old])
        assert %{status: 200, body: %{"result" => "0x20"}} = response
        assert Enum.map(sends, & &1.fleet) == Enum.map(fleets, & &1.name)

        Settle.await("state reads try the archive first", fn ->
          case call(tenant, fleets, "eth_getBalance", [@address, @old]) do
            {%{body: %{"result" => "0x20"}}, [%{fleet: first}]} when first == archive.name ->
              {:ok, :learned}

            {response, sends} ->
              assert response.body["result"] == "0x20"
              Enum.map(sends, & &1.fleet)
          end
        end)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The gateway serves blocks some way below the bound it names, so its refusals of 9500 move a
  # read of 9500 to a peer but must not move a read of 9700 off it.
  test "a gateway's code-1 state refusal moves a read of the refused block to a peer, and a newer block stays on the gateway" do
    fleets =
      for name <- ["gateway", "peer-a", "peer-b", "peer-c"],
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    [gateway | peers] = fleets

    try do
      for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, @head})
      tenant = Tenant.open!(fleets)

      try do
        observe_heads(tenant, fleets)
        refusal = state_refusal([9728], 9500)
        Fleet.script(gateway, "eth_getBalance", [], {:error, 1, refusal})

        for _ <- 1..2 do
          {response, sends} =
            call(tenant, fleets, "eth_getBalance", [@address, "0x251c"], gateway.name)

          assert %{status: 200, body: %{"error" => %{"code" => 1, "message" => ^refusal}}} =
                   response

          assert Enum.map(sends, & &1.fleet) == [gateway.name]
          assert :ok = Lasso.Diagnostics.drain_projections()
        end

        # The priority route defers a provider only on learned history, so the failures these
        # refusals add to outcome statistics cannot reorder the gateway.
        for peer <- peers, do: Fleet.script(peer, "eth_getBalance", [], {:answer, "0x30"})

        first_peer = hd(peers).name

        Settle.await("a read of the refused block goes to a peer, not the gateway", fn ->
          case call(tenant, fleets, "eth_getBalance", [@address, "0x251c"]) do
            {%{body: %{"result" => "0x30"}}, [%{fleet: ^first_peer}]} ->
              {:ok, :learned}

            {_response, sends} ->
              Enum.map(sends, & &1.fleet)
          end
        end)

        Fleet.script(gateway, "eth_getBalance", [], {:answer, "0x20"})

        for peer <- peers,
            do: Fleet.script(peer, "eth_getBalance", [], {:error, -32_603, "internal error"})

        {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @old])
        assert %{status: 200, body: %{"result" => "0x20"}} = response
        assert Enum.map(sends, & &1.fleet) == [gateway.name]
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # With no qualified head, these refusals keep the ordinary three-send cap.
  test "a code-1 state refusal or a missing state fails over to a peer, and the last refusal reaches the client when every provider refuses" do
    fleets =
      for name <- ["refuser", "peer", "last"],
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    [refuser, peer, _last] = fleets

    try do
      tenant = Tenant.open!(fleets)

      try do
        for {code, message} <- [
              {1, state_refusal([9728], 9700)},
              {-32_002, "No state available for block 9700 (0x25e4)"}
            ] do
          Fleet.script(refuser, "eth_getBalance", [], {:error, code, message})
          Fleet.script(peer, "eth_getBalance", [], {:answer, "0x20"})

          {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @old])
          assert %{status: 200, body: %{"result" => "0x20"}} = response
          assert Enum.map(sends, & &1.fleet) == [refuser.name, peer.name]

          for fleet <- fleets,
              do: Fleet.script(fleet, "eth_getBalance", [], {:error, code, message})

          {response, sends} = call(tenant, fleets, "eth_getBalance", [@address, @old])
          assert %{"code" => ^code, "message" => ^message} = response.body["error"]
          assert length(sends) == 3
        end
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp state_refusal(bounds, refused) do
    trace =
      bounds
      |> Enum.with_index()
      |> Enum.map_join("; ", fn {bound, i} ->
        "up-#{i} - Upstream lower height #{bound} of type STATE is greater than #{refused}"
      end)

    "no available upstreams to process a request. Cause - " <> trace
  end

  defp observe_heads(tenant, fleets) do
    topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
    :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)
    profile = tenant.profile

    try do
      for fleet <- fleets do
        provider = fleet.name
        {response, _sends} = call(tenant, fleets, "eth_blockNumber", [], provider)
        assert response.body["result"] == @head
        assert_receive %HeadObserved{profile: ^profile, provider_id: ^provider}
      end
    after
      Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
    end
  end

  defp call(tenant, fleets, method, params, provider \\ nil) do
    query = if provider, do: "?provider_override=" <> provider, else: ""

    Settle.closed(
      fn -> Rpc.call(%{rpc_url: tenant.rpc_url <> query}, method, params) end,
      fleets,
      %{method: method, params: params}
    )
  end
end
