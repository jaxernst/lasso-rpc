defmodule Lasso.Harness.UpstreamIdleConnectionTest do
  @moduledoc """
  An upstream closes a connection that sat idle past its keep-alive. When that close crosses
  Lasso's next request on the wire, the request is lost, so Lasso must not pick a
  connection that has been idle that long.
  """
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag timeout: 60_000

  # Just past Lasso's 2 s idle limit. The test shows that a connection idle past 2.2 s isn't
  # reused here, not that the limit is exactly 2 s: a slow runner can stretch the 2.4 s gap.
  @keep_alive_ms 2_200
  @address "0x" <> String.duplicate("11", 20)

  setup do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test = self()
    spawn_link(fn -> accept_loop(listener, test, 1) end)

    upstream = %{name: "idle-#{Unique.integer()}", url: "http://127.0.0.1:#{port}"}
    %{upstream: upstream}
  end

  @tag feature: ["core-idle-connection-1"]
  test "a read after the upstream's keep-alive goes out on a new connection", c do
    with_tenant(c.upstream, fn tenant ->
      first = read!(tenant, 1)
      Process.sleep(@keep_alive_ms + 200)

      assert read!(tenant, 2) != first
      refute_received {:request_on_expired_connection, _connection}
    end)
  end

  @tag feature: ["core-idle-connection-1"]
  test "reads in quick succession reuse connections", c do
    with_tenant(c.upstream, fn tenant ->
      connections = for n <- 1..8, do: read!(tenant, n)
      assert length(Enum.uniq(connections)) < length(connections)
    end)
  end

  defp with_tenant(upstream, fun) do
    tenant = Tenant.open!([upstream])

    try do
      fun.(tenant)
    after
      Tenant.close!(tenant)
    end
  end

  # Returns the number of the connection the upstream answered the read on.
  defp read!(tenant, n) do
    params = [@address, "0x#{n}"]
    assert %{body: %{"result" => "0x20"}} = Rpc.call(tenant, "eth_getBalance", params)
    assert_received {:answered, ^params, connection}
    connection
  end

  defp accept_loop(listener, test, connection) do
    {:ok, socket} = :gen_tcp.accept(listener)
    spawn_link(fn -> serve(socket, test, connection, now()) end)
    accept_loop(listener, test, connection + 1)
  end

  # The socket stays open past the keep-alive and closes unanswered on the next request, which
  # is what Lasso sees when the upstream's close and its own request cross.
  defp serve(socket, test, connection, idle_since) do
    case request(socket, "") do
      {:ok, request} ->
        if now() - idle_since > @keep_alive_ms do
          send(test, {:request_on_expired_connection, connection})
          :gen_tcp.close(socket)
        else
          send(test, {:answered, request["params"], connection})
          :ok = :gen_tcp.send(socket, response(request))
          serve(socket, test, connection, now())
        end

      :closed ->
        :ok
    end
  end

  defp request(socket, buffer) do
    with [headers, body] <- String.split(buffer, "\r\n\r\n", parts: 2),
         [_, length] = Regex.run(~r/content-length:\s*(\d+)/i, headers),
         true <- byte_size(body) >= String.to_integer(length) do
      {:ok, Jason.decode!(body)}
    else
      _incomplete ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, chunk} -> request(socket, buffer <> chunk)
          {:error, _reason} -> :closed
        end
    end
  end

  defp response(request) do
    result = if request["method"] == "eth_chainId", do: "0x7a69", else: "0x20"
    body = Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})

    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
      "content-length: #{byte_size(body)}\r\n\r\n" <> body
  end

  defp now, do: System.monotonic_time(:millisecond)
end
