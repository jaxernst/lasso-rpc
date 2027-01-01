defmodule Lasso.Harness.WebSocketAdmissionTest do
  use ExUnit.Case, async: false

  alias Lasso.JSONRPC.Error
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  alias LassoWeb.RPCSocket

  @moduletag :harness
  @moduletag feature: ["core-outcome-1"]

  defmodule Adapter do
    @behaviour LassoWeb.RPC.Admission
    def admit(event), do: Application.fetch_env!(:lasso, :admission_fixture).(event)
  end

  test "a host sees the actual socket owner and can refuse a message and revoke access" do
    fleet = Fleet.start!(self(), "ws-admission")
    tenant = Tenant.open!([fleet])
    owner = self()
    actor = make_ref()
    route = %{profile: tenant.profile, strategy: :priority, notify: owner}
    denial = Error.new(-32_005, "fixture refused")
    Application.put_env(:lasso, :admission, Adapter)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    Application.put_env(:lasso, :admission_fixture, fn
      {:connect, _transport} ->
        {:ok, route, actor}

      {:message, ["eth_chainId"], 1, ^actor} ->
        {:ok, route, actor}

      {:message, ["eth_chainId", "net_version"], 2, ^actor} ->
        {:ok, route, {:batch, actor}}

      {:message, ["eth_getBalance"], 1, ^actor} ->
        {:error, denial}
    end)

    on_exit(fn ->
      for key <- [:admission, :admission_fixture, :outcome_callback],
          do: Application.delete_env(:lasso, key)
    end)

    wire =
      tenant
      |> Tenant.credentials()
      |> Map.fetch!(:rpc_url)
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference

    try do
      assert_receive {:lasso_socket_connected, socket, ^actor}, 1_000
      Rpc.send!(wire, "eth_chainId", [], 1)
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}
      assert %{"id" => 1, "result" => "0x7A69"} = Jason.decode!(bytes)
      assert_receive {:outcome, %{actor_scope: ^actor, ending: :local_success}}

      Client.cast(
        wire.pid,
        {:send,
         [
           %{jsonrpc: "2.0", method: "eth_chainId", id: 2},
           %{jsonrpc: "2.0", method: "net_version", id: 3}
         ]}
      )

      # The first batch in a fresh VM can take longer than the default 100 ms.
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 1_000
      assert [%{"id" => 2}, %{"id" => 3}] = Jason.decode!(bytes)

      for method <- ["eth_chainId", "net_version"] do
        assert_receive {:outcome, %{actor_scope: {:batch, ^actor}, method: ^method}}
      end

      Application.put_env(:lasso, :admission_fixture, fn
        {:message, ["eth_getBalance"], 1, ^actor} -> {:error, denial}
      end)

      Rpc.send!(wire, "eth_getBalance", ["0x1", "latest"], 4)
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}
      assert Jason.decode!(bytes) == Error.to_response(denial, 4)
      assert_receive {:outcome, %{actor_scope: ^actor, billable?: false}}
      refute_receive {:fleet, _, %{request: %{"method" => "eth_getBalance"}}}

      Application.put_env(:lasso, :admission_fixture, fn _ -> throw("fixture callback failed") end)

      Rpc.send!(wire, "eth_getBalance", ["0x1", "latest"], 5)
      assert_receive {:rpc_frame, ^ref, {:text, bytes}}
      assert %{"id" => 5, "error" => %{"code" => -32_008}} = Jason.decode!(bytes)
      assert_receive {:outcome, %{actor_scope: ^actor, billable?: false}}

      RPCSocket.close(socket, "fixture revoked")
      assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1008, "fixture revoked"}}}, 1_000
    after
      close_client(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "connect refusals keep the host's HTTP response and delivery can close a socket" do
    fleet = Fleet.start!(self(), "ws-admission-delivery")

    tenant =
      Tenant.open!([fleet],
        providers: %{fleet.name => %{"ws_url" => fleet.ws_url, "subscribe_new_heads" => true}}
      )

    actor = make_ref()
    other = Tenant.open!([fleet])
    route = %{profile: tenant.profile, strategy: :priority}
    url = String.replace(tenant.rpc_url, "/rpc/", "/ws/rpc/")
    rejection = Error.new(-32_005, "upgrade refused")
    Application.put_env(:lasso, :admission, Adapter)
    owner = self()
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      Application.delete_env(:lasso, :admission)
      Application.delete_env(:lasso, :admission_fixture)
      Application.delete_env(:lasso, :outcome_callback)
    end)

    try do
      Application.put_env(:lasso, :admission_fixture, fn
        {:connect, _} -> {:error, {429, [{"retry-after", "1"}], rejection}}
      end)

      headers = [
        {"connection", "upgrade"},
        {"upgrade", "websocket"},
        {"sec-websocket-version", "13"},
        {"sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16))}
      ]

      assert {:ok, %{status: 429, headers: headers, body: body}} =
               :get |> Finch.build(url, headers) |> Finch.request(Lasso.Finch)

      assert {"retry-after", "1"} in headers
      assert body == Jason.encode!(Error.to_response(rejection, nil))

      Application.put_env(:lasso, :admission_fixture, fn
        {:connect, _} ->
          {:ok, route, actor}

        {:message, ["eth_subscribe"], 1, ^actor} ->
          {:ok, route, actor}

        {:message, ["eth_chainId"], 1, ^actor} ->
          {:ok, %{route | profile: other.profile}, :message_scope}

        {:message, ["eth_unsubscribe"], 1, ^actor} ->
          {:ok, %{route | profile: other.profile}, :message_scope}

        {:delivery, subscription, ^actor} ->
          send(owner, {:delivery, subscription})
          {:close, "delivery refused"}
      end)

      wire = url |> String.replace("http://", "ws://") |> Rpc.wire!()
      ref = wire.reference

      try do
        Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
        assert_receive {:rpc_frame, ^ref, {:text, reply}}, 5_000
        assert %{"id" => 1, "result" => subscription} = Jason.decode!(reply)

        Rpc.send!(wire, "eth_chainId", [], 2)
        assert_receive {:rpc_frame, ^ref, {:text, reply}}
        assert %{"id" => 2, "result" => "0x7A69"} = Jason.decode!(reply)

        Rpc.send!(wire, "eth_unsubscribe", [subscription], 3)
        assert_receive {:rpc_frame, ^ref, {:text, reply}}

        assert %{"id" => 3, "error" => %{"message" => "Subscription route requires reconnecting"}} =
                 Jason.decode!(reply)

        assert_receive {:outcome,
                        %{
                          method: "eth_unsubscribe",
                          actor_scope: :message_scope,
                          billable?: false
                        }}

        Rpc.send!(wire, "eth_chainId", [], 4)
        assert_receive {:rpc_frame, ^ref, {:text, reply}}
        assert %{"id" => 4, "result" => "0x7A69"} = Jason.decode!(reply)

        upstream =
          Settle.await("upstream subscribed", fn ->
            case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
              nil -> :pending
              report -> {:ok, report}
            end
          end)

        hash = "0x" <> String.duplicate("1", 64)

        Fleet.notify(upstream, %{
          "number" => "0x10",
          "hash" => hash,
          "parentHash" => hash,
          "timestamp" => Fleet.block_timestamp()
        })

        assert_receive {:delivery, ^subscription}, 1_000
        assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1008, "delivery refused"}}}
        refute_receive {:rpc_frame, ^ref, _}
      after
        close_client(wire)
      end
    after
      Tenant.close!(other)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  test "a host close can send a final frame before a chosen close code" do
    fleet = Fleet.start!(self(), "ws-admission-close")

    tenant =
      Tenant.open!([fleet],
        providers: %{fleet.name => %{"ws_url" => fleet.ws_url, "subscribe_new_heads" => true}}
      )

    route = %{profile: tenant.profile, strategy: :priority, notify: self()}
    notice = Jason.encode!(Error.to_response(Error.new(-32_005, "fixture notice"), nil))
    Application.put_env(:lasso, :admission, Adapter)

    Application.put_env(:lasso, :admission_fixture, fn
      {:connect, %{params: %{"case" => kase}}} ->
        {:ok, route, kase}

      {:message, _methods, 1, kase} ->
        {:ok, route, kase}

      {:delivery, _subscription, "delivery"} ->
        {:close, "Profile replaced; reconnect", code: 1012, frame: notice}

      {:delivery, _subscription, "invalid"} ->
        {:close, "fixture invalid", code: 1006, frame: notice}
    end)

    on_exit(fn ->
      Application.delete_env(:lasso, :admission)
      Application.delete_env(:lasso, :admission_fixture)
    end)

    url =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")

    wires = Map.new(["host", "delivery", "invalid"], &{&1, Rpc.wire!(url <> "?case=" <> &1)})

    try do
      sockets =
        for _ <- 1..3, into: %{} do
          assert_receive {:lasso_socket_connected, socket, kase}, 1_000
          {kase, socket}
        end

      host = wires["host"]
      socket = sockets["host"]
      assert_raise ArgumentError, fn -> RPCSocket.close(socket, "bad", code: 1006) end
      assert_raise ArgumentError, fn -> RPCSocket.close(socket, "bad", frame: <<255>>) end
      Rpc.send!(host, "eth_chainId", [], 1)
      assert {:rpc_frame, _, {:text, reply}} = next_wire_event(host)
      assert %{"id" => 1, "result" => "0x7A69"} = Jason.decode!(reply)

      RPCSocket.close(socket, "Service restarting; reconnect", code: 1012, frame: notice)
      assert {:rpc_frame, _, {:text, ^notice}} = next_wire_event(host)

      assert {:rpc_disconnect, _, %{reason: {:remote, 1012, "Service restarting; reconnect"}}} =
               next_wire_event(host)

      for kase <- ["delivery", "invalid"] do
        Rpc.send!(wires[kase], "eth_subscribe", ["newHeads"], 1)
        assert {:rpc_frame, _, {:text, reply}} = next_wire_event(wires[kase], 5_000)
        assert %{"id" => 1, "result" => _subscription} = Jason.decode!(reply)
      end

      hash = "0x" <> String.duplicate("2", 64)

      upstreams =
        Settle.await("upstream subscribed", fn ->
          case Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
            [] -> :pending
            reports -> {:ok, reports}
          end
        end)

      for upstream <- upstreams do
        Fleet.notify(upstream, %{
          "number" => "0x10",
          "hash" => hash,
          "parentHash" => hash,
          "timestamp" => Fleet.block_timestamp()
        })
      end

      assert {:rpc_frame, _, {:text, ^notice}} = next_wire_event(wires["delivery"])

      assert {:rpc_disconnect, _, %{reason: {:remote, 1012, "Profile replaced; reconnect"}}} =
               next_wire_event(wires["delivery"])

      assert {:rpc_disconnect, _, %{reason: {:remote, 1008, reason}}} =
               next_wire_event(wires["invalid"])

      assert reason == "Subscription admission unavailable"
    after
      Enum.each(wires, fn {_kase, wire} -> close_client(wire) end)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  defp next_wire_event(%{reference: ref}, timeout \\ 1_000) do
    receive do
      {:rpc_frame, ^ref, _frame} = event -> event
      {:rpc_disconnect, ^ref, _reason} = event -> event
    after
      timeout -> flunk("no wire event")
    end
  end

  defp close_client(wire) do
    Rpc.close!(wire)
  catch
    :exit, {:noproc, _} -> :ok
  end
end
