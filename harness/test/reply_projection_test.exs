defmodule Lasso.Harness.ReplyProjectionTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Response
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-outcome-2"]

  @balance %{method: "eth_getBalance", params: ["0x1", "latest"]}
  @call %{method: "eth_call", params: [%{to: "0x2", data: "0x"}, "latest"]}
  @reverted %{"code" => 3, "message" => "execution reverted", "data" => "0x08c379a0"}
  @generic %{"code" => 3, "message" => "Internal error"}
  @failure [:lasso, :rpc, :reply, :hook, :failure]

  setup do
    previous =
      Map.new([:reply_callback, :outcome_callback], &{&1, Application.fetch_env(:lasso, &1)})

    test_pid = self()
    handler = "reply-projection-failure-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      @failure,
      fn _event, %{count: 1}, _metadata, _ -> send(test_pid, :projection_failed) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)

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

  test "the callback context names the profiles, the producing provider and relayed replies" do
    with_fleet(&names_context/1)
  end

  test "a failing or malformed callback delivers results unchanged and errors as a generic error" do
    with_fleet(&fails_closed/1)
  end

  test "the requested profile is the profile the path named, or nil" do
    with_fleet(&names_requested_profile/1)
  end

  test "a returned value is encoded once and those bytes are delivered" do
    with_fleet(&encodes_once/1)
  end

  test "a projected batch keeps its upstream bytes charged through handoff" do
    with_fleet(&charges_batches/1)
  end

  test "a projected batch refused byte capacity keeps its upstream facts, bills nothing and projects once" do
    with_fleet(fn ctx -> with_response_budget(16_384, fn -> refused_batch(ctx) end) end)
  end

  test "rejected envelopes and notifications never reach the callback" do
    with_fleet(&skips_envelopes/1)
  end

  test "projection leaves Outcomes, billing facts and upstream sends unchanged" do
    with_fleet(&keeps_facts/1)
  end

  defp projects_replies(ctx) do
    project(fn
      {:ok, %Response.Success{}}, %{method: "eth_getBalance"} -> {:ok, "0xbeef"}
      {:error, %JError{code: 3} = error}, _ -> {:error, %{error | code: -32_050}}
    end)

    assert exchange(ctx) ==
             expected({:result, "0xbeef"}, {:error, %{@reverted | "code" => -32_050}})

    project(fn
      {:ok, _}, _ -> {:ok, :failed}
      {:error, error}, _ -> {:error, %{error | message: "masked", data: %{"kept" => [1]}}}
    end)

    assert exchange(ctx) ==
             expected(
               {:result, "failed"},
               {:error, %{"code" => 3, "message" => "masked", "data" => %{"kept" => [1]}}}
             )

    refute_received :projection_failed
  end

  defp names_context(ctx) do
    owner = self()

    Application.put_env(:lasso, :reply_callback, fn reply, context ->
      send(owner, {:context, context.request_id, reply, context})
      reply
    end)

    Fleet.script(ctx.fleet, "eth_estimateGas", [], {:status, 500, [], "upstream down"})

    http(ctx.tenant, request(@balance, "success"))
    http(ctx.tenant, request(@call, "relayed"))
    http(ctx.tenant, request(%{method: "eth_estimateGas", params: [%{}]}, "normalized"))
    http(ctx.tenant, request(%{method: "eth_sendTransaction", params: [%{}]}, "local"))
    ws(ctx.wire, request(%{method: "eth_unsubscribe", params: ["0xabc"]}, "unsubscribe"))

    profile = ctx.tenant.profile
    provider = ctx.fleet.name

    shared = %{
      chain_id: 31_337,
      origin: :client,
      batch_position: nil,
      service_profile: profile,
      effective_profile: profile
    }

    assert_received {:context, "success", {:ok, %Response.Success{}}, success}

    assert Map.take(success, [:method, :requested_profile, :provider_id, :relayed?]) ==
             %{
               method: "eth_getBalance",
               requested_profile: profile,
               provider_id: provider,
               relayed?: true
             }

    assert_received {:context, "relayed", {:error, %JError{source: :jsonrpc}}, relayed}
    assert %{provider_id: ^provider, relayed?: true, ingress_transport: :http} = relayed

    assert_received {:context, "normalized", {:error, %JError{source: source}}, normalized}
    assert source != :jsonrpc
    assert %{provider_id: ^provider, relayed?: false, method: "eth_estimateGas"} = normalized

    assert_received {:context, "local", {:error, %JError{}}, local}
    assert %{provider_id: nil, relayed?: false, method: "eth_sendTransaction"} = local

    assert_received {:context, "unsubscribe", {:ok, false}, unsubscribe}
    assert %{provider_id: nil, relayed?: false, ingress_transport: :ws} = unsubscribe

    for context <- [success, relayed, normalized, local, unsubscribe],
        do: assert(Map.take(context, Map.keys(shared)) == shared)
  end

  defp fails_closed(ctx) do
    broken = ~s({"jsonrpc":"1.0","id":"wrong","result":1})

    callbacks = [
      fn _reply, _context -> raise "host failure" end,
      fn _reply, _context -> :malformed end,
      fn
        {:ok, %Response.Success{} = success}, _ -> {:ok, %{success | raw_bytes: broken}}
        {:error, error}, _ -> {:error, %{error | code: "bad"}}
      end,
      fn
        {:ok, _}, _ -> {:ok, %{"pid" => self()}}
        {:error, error}, _ -> {:error, %{error | message: nil}}
      end,
      fn
        {:ok, _}, _ -> {:ok, %JError{code: 1, message: "not a result"}}
        {:error, error}, _ -> {:error, %{error | data: self()}}
      end,
      fn
        {:ok, _}, _ -> {:ok, %{"nested" => [failing_encoder()]}}
        {:error, error}, _ -> {:error, %{error | data: %{"nested" => failing_encoder()}}}
      end,
      fn
        {:ok, _}, _ -> {:ok, Jason.Fragment.new("{")}
        {:error, error}, _ -> {:error, %{error | data: Jason.Fragment.new("{")}}
      end
    ]

    for callback <- callbacks do
      Application.put_env(:lasso, :reply_callback, callback)
      assert exchange(ctx) == expected({:result, "0x1234"}, {:error, @generic})

      for _ <- 1..8, do: assert_received(:projection_failed)
      refute_received :projection_failed
    end

    Application.delete_env(:lasso, :reply_callback)
    assert exchange(ctx) == expected({:result, "0x1234"}, {:error, @reverted})
  end

  defp names_requested_profile(ctx) do
    owner = self()

    Application.put_env(:lasso, :reply_callback, fn reply, context ->
      send(owner, {:requested, context.request_id, context.requested_profile})
      reply
    end)

    with_default_profile(ctx.tenant, fn default ->
      default_wire = default |> ws_url() |> Rpc.wire!()

      try do
        for {tenant, wire, path} <- [
              {ctx.tenant, ctx.wire, "named"},
              {default, default_wire, "absent"}
            ] do
          http(tenant, request(@balance, path <> "-routed"))

          http(
            tenant,
            request(%{method: "eth_sendTransaction", params: [%{}]}, path <> "-refused")
          )

          ws(
            wire,
            request(%{method: "eth_unsubscribe", params: ["0xabc"]}, path <> "-subscription")
          )
        end
      after
        Rpc.close!(default_wire)
      end
    end)

    for {path, requested} <- [{"named", ctx.tenant.profile}, {"absent", nil}],
        surface <- ["routed", "refused", "subscription"] do
      id = path <> "-" <> surface
      assert_received {:requested, ^id, ^requested}
    end
  end

  defp encodes_once(ctx) do
    project(fn
      {:ok, _}, _ -> {:ok, %{"once" => once_encoder()}}
      {:error, error}, _ -> {:error, %{error | data: [once_encoder()]}}
    end)

    assert exchange(ctx) ==
             expected(
               {:result, %{"once" => "first"}},
               {:error, %{@reverted | "data" => ["first"]}}
             )

    refute_received :projection_failed
  end

  defp once_encoder do
    calls = :counters.new(1, [])

    Jason.Fragment.new(fn _opts ->
      :ok = :counters.add(calls, 1, 1)
      if :counters.get(calls, 1) == 1, do: ~s("first"), else: raise("encoded twice")
    end)
  end

  defp failing_encoder, do: Jason.Fragment.new(fn _opts -> raise "encoder failure" end)

  defp charges_batches(ctx) do
    owner = self()
    handler = "reply-projection-released-#{inspect(owner)}"

    :telemetry.attach(
      handler,
      [:lasso, :upstream_admission, :released],
      fn
        _, _, %{reason: reason, retained?: true}, _
        when reason in [:projected, :batch_serialized, :batch_sent, :websocket_sent] ->
          send(owner, {:released, reason})

        _, _, _, _ ->
          :ok
      end,
      nil
    )

    batch = [request(@balance, "balance"), request(@call, "call")]

    masking = fn
      {:ok, _}, _ -> {:ok, "0xbeef"}
      {:error, error}, _ -> {:error, %{error | message: "masked"}}
    end

    try do
      [plain, projected] =
        for callback <- [nil, masking] do
          if callback,
            do: project(callback),
            else: Application.delete_env(:lasso, :reply_callback)

          http(ctx.tenant, prefix(batch, "http-"))
          ws(ctx.wire, prefix(batch, "ws-"))
          released()
        end

      assert :websocket_sent in plain
      assert projected == plain
    after
      :telemetry.detach(handler)
    end
  end

  defp released, do: collect_released() |> Enum.sort()

  defp collect_released do
    receive do
      {:released, reason} -> [reason | collect_released()]
    after
      200 -> []
    end
  end

  defp refused_batch(ctx) do
    owner = self()
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))
    batch = prefix([request(@balance, "balance"), request(@call, "call")], "ws-")

    assert ctx.wire |> ws(batch) |> Enum.map(&reply/1) ==
             [{"ws-balance", {:result, "0x1234"}}, {"ws-call", {:error, @reverted}}]

    plain_outcomes = outcomes()
    plain_sends = sends(ctx.fleet)
    assert length(plain_sends) == 2

    assert [%{billable?: true, served_provider: provider}, %{error_code: 3}] =
             Enum.sort_by(plain_outcomes, & &1.method, :desc)

    assert is_binary(provider)

    project(fn {kind, _} = reply, context ->
      send(owner, {:hook, context.request_id})
      if kind == :ok, do: {:ok, String.duplicate("f", 32_768)}, else: reply
    end)

    unavailable = %{
      "code" => -32_000,
      "message" => "Request outcome unavailable after owner exit"
    }

    assert ctx.wire |> ws(batch) |> Enum.map(&reply/1) ==
             [{"ws-balance", {:error, unavailable}}, {"ws-call", {:error, unavailable}}]

    refused = outcomes()
    refused_sends = ctx.fleet |> sends() |> Enum.drop(length(plain_sends))
    assert Enum.sort(refused_sends) == Enum.sort(plain_sends)
    assert length(refused) == 2

    for outcome <- refused do
      assert %{ending: :local_error, error_code: -32_000, error_category: :server_error} = outcome
      refute outcome.billable?
    end

    assert upstream_facts(refused) == upstream_facts(plain_outcomes)
    assert_received {:hook, "ws-balance"}
    assert_received {:hook, "ws-call"}
    refute_received {:hook, _}

    Settle.await("batch leases released", fn ->
      case UpstreamAdmission.stats() do
        %{response_bytes: 0} -> {:ok, :released}
        stats -> stats
      end
    end)
  end

  defp upstream_facts(outcomes) do
    outcomes
    |> Enum.map(&Map.take(&1, [:method, :served_provider, :attempts, :upstream_kind]))
    |> Enum.sort()
  end

  defp with_response_budget(bytes, fun) do
    keys = [:upstream_inflight_response_byte_limit, :upstream_response_byte_limit]
    previous = Map.new(keys, &{&1, Application.fetch_env(:lasso, &1)})
    Application.put_env(:lasso, :upstream_inflight_response_byte_limit, bytes)
    Application.put_env(:lasso, :upstream_response_byte_limit, div(bytes, 2))
    restart_admission()

    try do
      fun.()
    after
      for {key, value} <- previous do
        case value do
          {:ok, limit} -> Application.put_env(:lasso, key, limit)
          :error -> Application.delete_env(:lasso, key)
        end
      end

      restart_admission()
    end
  end

  defp restart_admission do
    :ok = Supervisor.terminate_child(Lasso.Supervisor, UpstreamAdmission)
    {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, UpstreamAdmission)
  end

  defp skips_envelopes(ctx) do
    owner = self()

    Application.put_env(:lasso, :reply_callback, fn reply, context ->
      send(owner, {:projected, reply, context})
      reply
    end)

    notification = Map.delete(request(@balance, nil), :id)

    for body <- ["123", "null", ~s("text"), "[]", "[{", Jason.encode!(notification)],
        do: post(ctx.tenant, body)

    post(ctx.tenant, Jason.encode!([notification]))

    for body <- [123, nil, "text", []] do
      assert %{"jsonrpc" => "2.0", "error" => %{"code" => -32_600}} = ws(ctx.wire, body)
    end

    ref = ctx.wire.reference
    Client.cast(ctx.wire.pid, {:send, notification})
    Client.cast(ctx.wire.pid, {:send, [notification]})
    refute_receive {:rpc_frame, ^ref, _}, 300

    refute_received {:projected, _, _}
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

  defp project(callback), do: Application.put_env(:lasso, :reply_callback, callback)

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

  defp with_default_profile(tenant, fun) do
    file = Path.join(System.fetch_env!("LASSO_PROFILES_DIR"), "public.yml")
    original = File.read!(file)

    serving =
      tenant.file |> File.read!() |> String.replace("slug: #{tenant.profile}", "slug: public")

    default = %{
      tenant
      | rpc_url: String.replace(tenant.rpc_url, "/profile/#{tenant.profile}", "")
    }

    File.write!(file, serving)

    try do
      assert :ok = Lasso.Diagnostics.reload_profiles()

      Settle.await("default profile route", fn ->
        case Rpc.call(default, "eth_chainId") do
          %{body: %{"result" => "0x7a69"}} -> {:ok, :routed}
          other -> other
        end
      end)

      fun.(default)
    after
      File.write!(file, original)
      assert :ok = Lasso.Diagnostics.reload_profiles()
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

  defp expected(balance, call) do
    for {balance_id, call_id} <- [
          {"http-balance", "http-call"},
          {"http-batch-balance", "http-batch-call"},
          {"ws-balance", "ws-call"},
          {"ws-batch-balance", "ws-batch-call"}
        ],
        do: [{balance_id, balance}, {call_id, call}]
  end

  defp request(%{method: method, params: params}, id),
    do: %{jsonrpc: "2.0", id: id, method: method, params: params}

  defp prefix(batch, prefix), do: Enum.map(batch, &%{&1 | id: prefix <> &1.id})

  defp http(tenant, body) do
    {_status, bytes} = post(tenant, Jason.encode!(body))
    Jason.decode!(bytes)
  end

  defp post(tenant, body) do
    {:ok, %{status: status, body: bytes}} =
      Finch.build(:post, tenant.rpc_url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch)

    {status, bytes}
  end

  defp ws(wire, body) do
    ref = wire.reference
    Client.cast(wire.pid, {:send, body})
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
