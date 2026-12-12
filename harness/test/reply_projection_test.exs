defmodule Lasso.Harness.ReplyProjectionTest do
  use ExUnit.Case, async: false

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Response
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-outcome-2"]

  @balance %{method: "eth_getBalance", params: ["0x1", "latest"]}
  @call %{method: "eth_call", params: [%{to: "0x2", data: "0x"}, "latest"]}
  @failure [:lasso, :rpc, :reply, :hook, :failure]

  setup do
    previous =
      Map.new([:reply_callback, :outcome_callback], &{&1, Application.fetch_env(:lasso, &1)})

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

  test "a host callback projects replies on HTTP and WebSocket, single and batch" do
    with_fleet(&projects_replies/1)
  end

  test "a failing callback delivers results unchanged and errors as a generic error" do
    with_fleet(&fails_closed/1)
  end

  test "projection leaves Outcomes, billing facts and upstream sends unchanged" do
    with_fleet(&keeps_facts/1)
  end

  defp projects_replies(ctx) do
    owner = self()

    Application.put_env(:lasso, :reply_callback, fn reply, context ->
      send(owner, {:projected, reply, context})

      case reply do
        {:ok, %Response.Success{}} when context.method == "eth_getBalance" -> {:ok, "0xbeef"}
        {:error, %JError{code: 3} = error} -> {:error, %{error | code: -32_050}}
        other -> other
      end
    end)

    projected = [{:result, "0xbeef"}, {:error, -32_050, "execution reverted", "0x08c379a0"}]
    assert exchange(ctx) == for(_ <- 1..4, do: projected)

    profile = ctx.tenant.profile
    provider = ctx.fleet.name

    assert_received {:projected, {:error, %JError{provider_id: ^provider, source: :jsonrpc}},
                     %{
                       request_id: "http-call",
                       method: "eth_call",
                       chain_id: 31_337,
                       origin: :client,
                       ingress_transport: :http,
                       batch_position: nil,
                       requested_profile: ^profile,
                       service_profile: ^profile,
                       effective_profile: ^profile
                     }}

    assert_received {:projected, {:ok, %Response.Success{}},
                     %{request_id: "ws-batch-balance", ingress_transport: :ws, batch_position: 0}}
  end

  defp fails_closed(ctx) do
    test_pid = self()
    handler = "reply-projection-failure-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      @failure,
      fn _event, %{count: 1}, _metadata, _ -> send(test_pid, :projection_failed) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for callback <- [fn _reply, _context -> raise "host failure" end, fn _, _ -> :malformed end] do
      Application.put_env(:lasso, :reply_callback, callback)
      generic = [{:result, "0x1234"}, {:error, 3, "Internal error", nil}]
      assert exchange(ctx) == for(_ <- 1..4, do: generic)

      for _ <- 1..8, do: assert_received(:projection_failed)
      refute_received :projection_failed
    end
  end

  defp keeps_facts(ctx) do
    owner = self()
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    runs =
      for callback <- [
            nil,
            fn
              {:ok, _}, _ -> {:ok, "0xbeef"}
              {:error, error}, _ -> {:error, %{error | code: -32_050}}
            end,
            fn _, _ -> raise "host failure" end
          ] do
        if callback,
          do: Application.put_env(:lasso, :reply_callback, callback),
          else: Application.delete_env(:lasso, :reply_callback)

        earlier = sends(ctx.fleet)
        replies = exchange(ctx)
        {replies, outcomes(), ctx.fleet |> sends() |> Enum.drop(length(earlier)) |> Enum.sort()}
      end

    [{plain, outcomes, sends} | projected] = runs
    assert length(outcomes) == 8 and length(sends) == 8
    assert Enum.count(outcomes, & &1.billable?) == 4

    for {replies, projected_outcomes, projected_sends} <- projected do
      refute replies == plain
      assert projected_outcomes == outcomes
      assert projected_sends == sends
    end
  end

  defp with_fleet(fun) do
    fleet = Fleet.start!(self(), "reply-projection")
    tenant = Tenant.open!([fleet])
    Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1234"})
    Fleet.script(fleet, "eth_call", [], {:error, 3, "execution reverted", "0x08c379a0"})
    wire = tenant |> ws_url() |> Rpc.wire!()

    try do
      fun.(%{fleet: fleet, tenant: tenant, wire: wire})
    after
      Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end

  defp exchange(%{tenant: tenant, wire: wire}) do
    batch = [request(@balance, "batch-balance"), request(@call, "batch-call")]

    [
      [
        http(tenant, request(@balance, "http-balance")),
        http(tenant, request(@call, "http-call"))
      ],
      http(tenant, prefix(batch, "http-")),
      [ws(wire, request(@balance, "ws-balance")), ws(wire, request(@call, "ws-call"))],
      ws(wire, prefix(batch, "ws-"))
    ]
    |> Enum.map(fn replies -> replies |> List.wrap() |> List.flatten() |> Enum.map(&reply/1) end)
  end

  defp request(%{method: method, params: params}, id),
    do: %{jsonrpc: "2.0", id: id, method: method, params: params}

  defp prefix(batch, prefix), do: Enum.map(batch, &%{&1 | id: prefix <> &1.id})

  defp http(tenant, body) do
    {:ok, %{status: 200, body: bytes}} =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!(body)
      )
      |> Finch.request(Lasso.Finch)

    Jason.decode!(bytes)
  end

  defp ws(wire, body) do
    ref = wire.reference
    Client.cast(wire.pid, {:send, body})
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  defp reply(%{"result" => result}), do: {:result, result}

  defp reply(%{"error" => error}),
    do: {:error, error["code"], error["message"], error["data"]}

  defp ws_url(tenant) do
    tenant.rpc_url
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
  end

  @outcome_facts [
    :method,
    :batch_position,
    :ingress_transport,
    :ending,
    :upstream_kind,
    :served_provider,
    :error_code,
    :error_category,
    :billable?,
    :attempts,
    :retries,
    :capability_exhaustion
  ]

  defp outcomes, do: collect_outcomes() |> Enum.sort()

  defp collect_outcomes do
    receive do
      {:outcome, %{method: method} = outcome} when method in ["eth_getBalance", "eth_call"] ->
        [Map.take(outcome, @outcome_facts) | collect_outcomes()]

      {:outcome, _other} ->
        collect_outcomes()
    after
      200 -> []
    end
  end

  defp sends(fleet) do
    for %{request: %{"method" => method} = request} <- Fleet.drain(fleet),
        method in ["eth_getBalance", "eth_call"],
        do: {method, request["params"]}
  end
end
