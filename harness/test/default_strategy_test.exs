defmodule Lasso.Harness.DefaultStrategyTest do
  use ExUnit.Case, async: false

  alias Lasso.RPC.Strategies.Registry
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-19"]
  @method "eth_getBalance"
  @surfaces [:http, :http_batch, :ws, :ws_batch, :subscription]

  defmodule Adapter do
    @behaviour LassoWeb.RPC.Admission
    def admit(event), do: Application.fetch_env!(:lasso, :admission_fixture).(event)
  end

  setup do
    owner = self()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)
  end

  test "a plain URL uses the chain's strategy, then the profile's, then the node's" do
    world(fn tenant, fleets ->
      assert strategies(tenant, "") == everywhere(Registry.default_strategy())

      profile_strategy!(tenant, "priority")
      configure!(tenant, fleets)
      assert strategies(tenant, "") == everywhere(:priority)
      for _ <- 1..10, do: assert(served_by(tenant, "") == "own")

      configure!(tenant, fleets, "round-robin")
      assert strategies(tenant, "") == everywhere(:load_balanced)
    end)
  end

  test "a strategy in the URL beats the setting, and a pinned URL ignores it" do
    world(fn tenant, fleets ->
      profile_strategy!(tenant, "load-balanced")
      configure!(tenant, fleets, "priority")

      assert strategies(tenant, "fastest/") == everywhere(:fastest)
      assert strategies(tenant, "provider/backup/") == everywhere(Registry.default_strategy())
      assert served_by(tenant, "provider/backup/") == "backup"
    end)
  end

  test "a profile's WebSocket URL reads every strategy it can name" do
    world(fn tenant, _fleets ->
      for {slug, strategy} <- [
            {"fastest", :fastest},
            {"load-balanced", :load_balanced},
            {"round-robin", :load_balanced},
            {"balanced-fast", :balanced_fast},
            {"latency-weighted", :balanced_fast},
            {"priority", :priority}
          ] do
        wire = wire!(tenant, slug <> "/")

        try do
          assert {slug, ws(wire)} == {slug, strategy}
        after
          Rpc.close!(wire)
        end
      end
    end)
  end

  test "a reload changes which upstreams an open WebSocket's reads and batch items reach" do
    world(fn tenant, fleets ->
      configure!(tenant, fleets, "load-balanced")
      wire = wire!(tenant, "")

      try do
        assert reached(wire, fleets) == %{reads: ["backup", "own"], batch: ["backup", "own"]}

        configure!(tenant, fleets, "priority")
        assert reached(wire, fleets) == %{reads: ["own"], batch: ["own"]}
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "a host grant that names no strategy uses the one its profile and chain set" do
    on_exit(fn ->
      for key <- [:admission, :admission_fixture], do: Application.delete_env(:lasso, key)
    end)

    world(fn tenant, fleets ->
      configure!(tenant, fleets, "priority")
      other = Tenant.open!(fleets, options(fleets, "fastest"))

      grant = fn profile ->
        Application.put_env(:lasso, :admission_fixture, fn
          {:delivery, _subscription, _scope} -> :ok
          _connect_or_message -> {:ok, %{profile: profile, strategy: nil}, :host}
        end)
      end

      grant.(tenant.profile)
      Application.put_env(:lasso, :admission, Adapter)
      wire = wire!(tenant, "")

      try do
        assert ws(wire) == :priority
        assert ws_batch(wire) == :priority
        assert subscription(wire) == :priority
        assert reached(wire, fleets) == %{reads: ["own"], batch: ["own"]}

        grant.(other.profile)
        assert ws(wire) == :fastest
      after
        Rpc.close!(wire)
        Application.delete_env(:lasso, :admission)
        Tenant.close!(other)
      end
    end)
  end

  test "a reload changes the strategy, also on an open WebSocket, and a refused one does not" do
    world(fn tenant, fleets ->
      wire = wire!(tenant, "")

      try do
        assert ws(wire) == Registry.default_strategy()

        configure!(tenant, fleets, "priority")
        assert ws(wire) == :priority
        assert http(tenant, "") == :priority

        reason = Tenant.reject_replace!(tenant, fleets, options(fleets, "cheapest"))
        assert inspect(reason) =~ "chains.anvil.strategy"
        assert ws(wire) == :priority
        assert http(tenant, "") == :priority

        configure!(tenant, fleets)
        assert ws(wire) == Registry.default_strategy()
        assert http(tenant, "") == Registry.default_strategy()
      after
        Rpc.close!(wire)
      end
    end)
  end

  defp world(scenario) do
    fleets = for name <- ["own", "backup"], do: Fleet.start!(self(), name)

    try do
      tenant = Tenant.open!(fleets, options(fleets))

      try do
        Enum.each(fleets, &Rpc.await_upstream_websocket(tenant, &1))
        flush()
        scenario.(tenant, fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp options(fleets, strategy \\ nil) do
    [
      providers:
        Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}}),
      chain: if(strategy, do: %{"strategy" => strategy}, else: %{})
    ]
  end

  defp configure!(tenant, fleets, strategy \\ nil),
    do: Tenant.replace!(tenant, fleets, options(fleets, strategy))

  # Tenant replacements keep the file's frontmatter, so the next one publishes this.
  defp profile_strategy!(tenant, strategy) do
    yaml = File.read!(tenant.file)
    changed = String.replace(yaml, "name:", "strategy: #{strategy}\nname:", global: false)
    File.write!(tenant.file, changed)
  end

  defp everywhere(strategy), do: Map.new(@surfaces, &{&1, strategy})

  # The strategy each client surface's Outcome reports for `path`.
  defp strategies(tenant, path) do
    wire = wire!(tenant, path)

    try do
      %{
        http: http(tenant, path),
        http_batch: http_batch(tenant, path),
        ws: ws(wire),
        ws_batch: ws_batch(wire),
        subscription: subscription(wire)
      }
    after
      Rpc.close!(wire)
    end
  end

  defp http(tenant, path) do
    assert %{body: %{"result" => _}} = Rpc.call(%{rpc_url: url(tenant, path)}, @method, params())
    reported(@method, 1)
  end

  defp http_batch(tenant, path) do
    {:ok, response} =
      Finch.build(
        :post,
        url(tenant, path),
        [{"content-type", "application/json"}],
        Jason.encode!(batch())
      )
      |> Finch.request(Lasso.Finch)

    assert [%{"result" => _}, %{"result" => _}] = Jason.decode!(response.body)
    reported(@method, 2)
  end

  defp ws(wire) do
    Rpc.send!(wire, @method, params())
    assert %{"result" => _} = frame(wire)
    reported(@method, 1)
  end

  defp ws_batch(wire) do
    Client.cast(wire.pid, {:send, batch()})
    assert [%{"result" => _}, %{"result" => _}] = frame(wire)
    reported(@method, 2)
  end

  defp subscription(wire) do
    Rpc.send!(wire, "eth_subscribe", ["newHeads"])
    assert %{"result" => subscription} = frame(wire)
    assert is_binary(subscription)
    reported("eth_subscribe", 1)
  end

  # The upstreams that received 20 single reads, and those that received a batch of 20. Each read
  # asks for its own address, so its arrival is told from every other's.
  defp reached(wire, fleets) do
    reads = for _ <- 1..20, do: address()

    for address <- reads do
      Rpc.send!(wire, @method, [address, "latest"])
      assert %{"result" => _} = frame(wire)
    end

    batch = for _ <- 1..20, do: address()

    items =
      for {address, id} <- Enum.with_index(batch),
          do: %{jsonrpc: "2.0", id: id, method: @method, params: [address, "latest"]}

    Client.cast(wire.pid, {:send, items})
    replies = frame(wire)
    assert length(replies) == 20 and Enum.all?(replies, &Map.has_key?(&1, "result"))
    flush()
    %{reads: receivers(fleets, reads), batch: receivers(fleets, batch)}
  end

  defp receivers(fleets, addresses) do
    received =
      for fleet <- fleets,
          %{request: %{"method" => @method, "params" => [address, _]}} <- Fleet.drain(fleet),
          address in addresses,
          do: {address, fleet.name}

    assert Enum.sort(Enum.map(received, &elem(&1, 0))) == Enum.sort(addresses)
    received |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
  end

  defp address do
    hex = Unique.integer() |> Integer.to_string(16) |> String.downcase()
    "0x" <> String.pad_leading(hex, 40, "0")
  end

  defp served_by(tenant, path) do
    assert %{body: %{"lasso_meta" => meta}} =
             Rpc.call(%{rpc_url: url(tenant, path) <> "?include_meta=body"}, @method, params())

    flush()
    meta["selected_provider"]["id"]
  end

  defp reported(method, count) do
    strategies =
      for _ <- 1..count do
        assert_receive {:outcome, %{method: ^method, strategy: strategy}}, 5_000
        strategy
      end

    assert [strategy] = Enum.uniq(strategies)
    strategy
  end

  defp flush do
    receive do
      {:outcome, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp frame(%{reference: ref}) do
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  defp batch,
    do: for(id <- 1..2, do: %{jsonrpc: "2.0", id: id, method: @method, params: params()})

  defp params, do: ["0x" <> String.duplicate("0", 40), "latest"]

  defp url(tenant, path), do: String.replace(tenant.rpc_url, "/priority/", "/" <> path)

  defp wire!(tenant, path) do
    tenant
    |> url(path)
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
    |> Rpc.wire!()
  end
end
