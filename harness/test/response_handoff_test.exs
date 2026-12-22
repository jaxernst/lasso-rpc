defmodule Lasso.Harness.ResponseHandoffTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-outcome-1", "core-outcome-2"]

  @balance %{method: "eth_getBalance", params: ["0x1", "latest"]}
  @call %{method: "eth_call", params: [%{to: "0x2", data: "0x"}, "latest"]}
  @reverted %{"code" => 3, "message" => "execution reverted", "data" => "0x08c379a0"}
  @unavailable %{"code" => -32_000, "message" => "Request outcome unavailable after owner exit"}

  setup do
    previous =
      Map.new([:reply_callback, :outcome_callback], &{&1, Application.fetch_env(:lasso, &1)})

    owner = self()
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, self(), &1}))

    # The harness's own readiness requests are projected too; only this test's ids count.
    Application.put_env(:lasso, :reply_callback, fn reply, context ->
      unless match?("harness-" <> _, context.request_id),
        do: send(owner, {:projected, context.request_id})

      reply
    end)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, callback} -> Application.put_env(:lasso, key, callback)
          :error -> Application.delete_env(:lasso, key)
        end
      end
    end)

    :ok
  end

  test "a WebSocket batch whose owner exits before handoff keeps facts and projects once" do
    fleet = Fleet.start!(self(), "response-handoff")
    tenant = Tenant.open!([fleet])
    Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1234"})
    Fleet.script(fleet, "eth_call", [], {:error, 3, "execution reverted", "0x08c379a0"})
    wire = tenant |> ws_url() |> Rpc.wire!()

    try do
      batch = [request(@balance, "balance"), request(@call, "call")]

      assert wire |> ws(batch) |> Enum.map(&reply/1) ==
               [{"balance", {:result, "0x1234"}}, {"call", {:error, @reverted}}]

      assert [{socket, %{billable?: true} = balance}, {socket, %{error_code: 3} = call}] =
               outcomes()

      plain = [balance, call]
      assert_received {:projected, "balance"}
      assert_received {:projected, "call"}
      refute_received {:projected, _}
      sent = length(Fleet.drain(fleet))

      Fleet.script(fleet, "eth_getBalance", [{:hold, :ws_batch}], {:answer, "0x1234"})
      late = Enum.map(batch, &%{&1 | id: "late-" <> &1.id})
      Client.cast(wire.pid, {:send, late})
      lose_lease(fleet, socket)

      assert wire |> frame() |> Enum.map(&reply/1) ==
               [{"late-balance", {:error, @unavailable}}, {"late-call", {:error, @unavailable}}]

      assert [{^socket, _}, {^socket, _}] = lost = outcomes()
      lost = Enum.map(lost, &elem(&1, 1))

      for outcome <- lost do
        assert %{
                 ending: :local_error,
                 error_code: -32_000,
                 error_category: :server_error,
                 billable?: false
               } = outcome
      end

      assert Enum.map(lost, &facts/1) == Enum.map(plain, &facts/1)
      assert Enum.all?(lost, &is_binary(&1.served_provider))
      assert_received {:projected, "late-balance"}
      assert_received {:projected, "late-call"}
      refute_received {:projected, _}
      assert length(sends(fleet, sent)) == 2

      Settle.await("response leases released", fn ->
        case UpstreamAdmission.stats() do
          %{response_bytes: 0} -> {:ok, :released}
          stats -> stats
        end
      end)
    after
      Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  # Holds the socket while the batch settles, then ends the batch owner while it still holds
  # the frame's lease, so the socket's adoption finds the lease gone.
  defp lose_lease(fleet, socket) do
    assert_receive {:fleet, _, %{action: {:hold, :ws_batch}}}, 5_000
    true = :erlang.suspend_process(socket)

    try do
      :ok = Fleet.release(fleet, :ws_batch, {:answer, "0x1234"})

      owner =
        Settle.await("settled batch frame queued for the socket", fn ->
          {:messages, messages} = Process.info(socket, :messages)

          case for(
                 {:rpc_item_result, _, pid, result} <- messages,
                 Capacity.lease(result),
                 do: pid
               ) do
            [pid] -> {:ok, pid}
            other -> other
          end
        end)

      %{reclaimed: reclaimed} = UpstreamAdmission.stats()
      Process.exit(owner, :kill)

      Settle.await("batch owner's lease reclaimed", fn ->
        case UpstreamAdmission.stats() do
          %{reclaimed: count} when count > reclaimed -> {:ok, count}
          stats -> stats
        end
      end)
    after
      true = :erlang.resume_process(socket)
    end
  end

  defp facts(outcome),
    do: Map.take(outcome, [:method, :batch_position, :served_provider, :attempts, :upstream_kind])

  defp request(%{method: method, params: params}, id),
    do: %{jsonrpc: "2.0", id: id, method: method, params: params}

  defp ws(wire, body) do
    Client.cast(wire.pid, {:send, body})
    frame(wire)
  end

  defp frame(wire) do
    ref = wire.reference
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  defp reply(%{"jsonrpc" => "2.0", "id" => id, "result" => result} = reply)
       when map_size(reply) == 3,
       do: {id, {:result, result}}

  defp reply(%{"jsonrpc" => "2.0", "id" => id, "error" => error} = reply)
       when map_size(reply) == 3,
       do: {id, {:error, error}}

  defp ws_url(tenant) do
    tenant.rpc_url
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
  end

  defp outcomes do
    collect_outcomes() |> Enum.sort_by(fn {_, outcome} -> outcome.batch_position end)
  end

  defp collect_outcomes do
    receive do
      {:outcome, pid, %{method: method} = outcome}
      when method in ["eth_getBalance", "eth_call"] ->
        [{pid, outcome} | collect_outcomes()]

      {:outcome, _pid, _other} ->
        collect_outcomes()
    after
      200 -> []
    end
  end

  defp sends(fleet, from) do
    for %{request: %{"method" => method}} <- fleet |> Fleet.drain() |> Enum.drop(from),
        method in ["eth_getBalance", "eth_call"],
        do: method
  end
end
