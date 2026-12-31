defmodule Lasso.Harness.OutcomeTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-outcome-1"]
  @method "eth_getBalance"

  setup do
    owner = self()
    previous = Application.get_env(:lasso, :outcome_callback)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
      raise "host callback failure"
    end)

    on_exit(fn ->
      if previous do
        Application.put_env(:lasso, :outcome_callback, previous)
      else
        Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    :ok
  end

  test "one upstream Outcome carries the fields a per-request billing host needs" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "billable-outcome-read"

      assert %{body: %{"id" => ^id, "result" => "0x1234"}} =
               Rpc.call(credentials, @method, ["0x9876", "latest"], id: id)

      provider = fleet.name

      assert_receive {:outcome,
                      %{
                        v: 1,
                        scope: :request,
                        origin: :client,
                        op_id: ^id,
                        batch_position: nil,
                        chain_id: 31_337,
                        method: @method,
                        ingress_transport: :http,
                        ending: :upstream_success,
                        upstream_kind: :success,
                        served_provider: ^provider,
                        error_code: nil,
                        error_category: nil,
                        capability_exhaustion: false,
                        attempts: 1,
                        retries: 0,
                        estimated_cu: nil,
                        billable?: true
                      } = outcome},
                     1_000

      refute Map.has_key?(outcome, :client)
      refute Map.has_key?(outcome, :diagnostic)
      refute inspect(outcome) =~ "0x9876"
      refute inspect(outcome) =~ "0x1234"
      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "one HTTP envelope Outcome for invalid JSON carries no item or billable fields" do
    with_fleet(fn _fleet, credentials ->
      id = "unparsable-outcome-envelope"
      assert %{status: 400} = post(credentials, id, "[{")

      assert_receive {:outcome,
                      %{
                        v: 1,
                        scope: :envelope,
                        op_id: ^id,
                        ingress_transport: :http,
                        http_status: 400,
                        method: nil,
                        item_count: nil,
                        batch_position: nil,
                        attempts: nil,
                        retries: nil,
                        estimated_cu: nil,
                        ending: :local_error,
                        error_code: -32_700,
                        upstream_kind: nil,
                        served_provider: nil,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "invalid query encoding produces one rejection envelope" do
    with_fleet(fn _fleet, credentials ->
      id = "bad-query-encoding-envelope"
      credentials = %{credentials | rpc_url: credentials.rpc_url <> "?q=%FF"}
      body = ~s({"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1})
      assert %{status: 400, body: wire} = post(credentials, id, body)
      assert %{"error" => %{"code" => -32_700}, "id" => nil} = Jason.decode!(wire)

      assert_receive {:outcome,
                      %{
                        op_id: ^id,
                        scope: :envelope,
                        http_status: 400,
                        error_code: -32_700,
                        method: nil,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "an empty batch produces one rejection envelope without an item" do
    with_fleet(fn _fleet, credentials ->
      id = "empty-batch-outcome-envelope"
      assert %{status: 200, body: wire} = post(credentials, id, "[]")
      assert %{"error" => %{"code" => -32_600}, "id" => nil} = Jason.decode!(wire)

      assert_receive {:outcome,
                      %{
                        op_id: ^id,
                        scope: :envelope,
                        http_status: 200,
                        error_code: -32_600,
                        method: nil,
                        item_count: nil,
                        batch_position: nil,
                        attempts: nil,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "batch items retain their position, including unsupported and local requests" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "batch-outcome-positions"

      items = [
        %{jsonrpc: "2.0", method: @method, params: ["0x1", "latest"], id: 0},
        %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: 1},
        %{jsonrpc: "2.0", method: "eth_subscribe", params: ["newHeads"], id: 2}
      ]

      assert %{status: 200, body: body} = post(credentials, id, Jason.encode!(items))
      assert Enum.map(Jason.decode!(body), & &1["id"]) == [0, 1, 2]

      for {position, method, billable?} <-
            [{0, @method, true}, {1, "eth_chainId", false}, {2, "eth_subscribe", false}] do
        assert_receive {:outcome,
                        %{
                          op_id: ^id,
                          batch_position: ^position,
                          method: ^method,
                          billable?: ^billable?
                        }},
                       1_000
      end

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "an upstream application error keeps its provider and is never billed" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:error, -32_602, "invalid argument"})
      id = "upstream-error-outcome"
      provider = fleet.name

      assert %{body: %{"error" => %{"code" => -32_602}}} =
               Rpc.call(credentials, @method, ["0x1", "latest"], id: id)

      assert_receive {:outcome,
                      %{
                        op_id: ^id,
                        ending: :upstream_error,
                        upstream_kind: :application_error,
                        served_provider: ^provider,
                        error_code: -32_602,
                        error_category: :deterministic,
                        attempts: 1,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "a disconnected WebSocket caller settles its pending request exactly once" do
    with_fleet(fn fleet, credentials ->
      terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
      token = make_ref()
      owner = self()

      Fleet.script(
        fleet,
        @method,
        [],
        {:respond,
         fn _ ->
           send(owner, :upstream_dispatched)
           {:hold, token}
         end}
      )

      wire =
        credentials.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      Rpc.send!(wire, @method, ["0x1", "latest"], 1)

      try do
        assert_receive :upstream_dispatched, 1_000
        Rpc.close!(wire)

        assert_receive {:outcome,
                        %{
                          method: @method,
                          ingress_transport: :ws,
                          ending: :caller_gone,
                          op_id: op_id,
                          attempts: nil,
                          retries: nil,
                          dispatch_certainty: nil,
                          billable?: false
                        }},
                       1_000

        {_, _, terminal} =
          Settle.event(terminals, fn metadata ->
            metadata.method == @method and metadata.ingress_transport == :ws
          end)

        assert is_binary(op_id)
        assert terminal.request_id == op_id
        refute_receive {:outcome, %{ingress_transport: :ws}}
      after
        Fleet.release(fleet, token, {:answer, "0x0"})
      end
    end)
  end

  test "WebSocket publishes one Outcome for each reply, including a unary subscription error" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})

      wire =
        credentials.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      try do
        Rpc.send!(wire, @method, ["0x1", "latest"], 1)
        Rpc.send!(wire, "eth_subscribe", ["unsupported"], 2)

        assert_receive {:outcome, %{method: @method, ingress_transport: :ws, billable?: true}},
                       1_000

        assert_receive {:outcome,
                        %{
                          method: "eth_subscribe",
                          ingress_transport: :ws,
                          error_code: -32_602,
                          billable?: false
                        }},
                       1_000

        refute_receive {:outcome, %{ingress_transport: :ws}}
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "the HTTP request process hands off the selected Outcome before the adapter sends" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "outcome-before-adapter-send"
      request_process = self()
      owner = self()

      Application.put_env(:lasso, :outcome_callback, fn outcome ->
        send(owner, {:handoff, self(), outcome})
      end)

      uri = URI.parse(credentials.rpc_url)
      body = Jason.encode!(%{jsonrpc: "2.0", id: id, method: @method, params: ["0x1", "latest"]})

      conn =
        Plug.Test.conn(:post, uri.path, body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("x-request-id", id)
        |> Plug.Conn.register_before_send(fn conn ->
          assert_received {:handoff, ^request_process, %{op_id: ^id, billable?: true}}
          conn
        end)

      assert %{status: 200} = LassoWeb.Endpoint.call(conn, [])
    end)
  end

  test "embedded execution returns its Outcome and leaves publication to its caller" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = "embedded-outcome-ownership"

      %URI{path: path} = URI.parse(credentials.rpc_url)
      ["rpc", "profile", profile | _] = String.split(path, "/", trim: true)

      for transport <- [:http, :unavailable] do
        opts = %Lasso.RPC.RequestOptions{
          profile: profile,
          timeout_ms: 1_000,
          request_id: id,
          ingress_transport: transport
        }

        assert {:ok, response, %{outcome: %{op_id: ^id, ingress_transport: ^transport}}} =
                 Lasso.RPC.RequestPipeline.execute_via_channels(
                   31_337,
                   @method,
                   ["0x1", "latest"],
                   opts
                 )

        Lasso.RPC.Response.Capacity.release(response, :consumed)
        refute_receive {:outcome, %{op_id: ^id}}
      end
    end)
  end

  test "a long HTTP identifier normalizes identically for forwarded, local and refused batch items" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      id = String.duplicate("x", 150)
      normalized = "sha256:" <> Base.url_encode64(:crypto.hash(:sha256, id), padding: false)

      methods = [
        {@method, ["0x1", "latest"]},
        {"eth_chainId", []},
        {"eth_subscribe", ["newHeads"]}
      ]

      requests =
        for {{method, params}, index} <- Enum.with_index(methods),
            do: %{jsonrpc: "2.0", method: method, params: params, id: index}

      assert %{status: 200} = post(credentials, id, Jason.encode!(requests))

      for index <- 0..2 do
        assert_receive {:outcome, %{op_id: ^normalized, batch_position: ^index}}, 1_000
      end
    end)
  end

  test "bad form encoding and an unacceptable response format publish envelope Outcomes" do
    with_fleet(fn _fleet, credentials ->
      for {id, headers, body, status, code} <- [
            {"bad-encoding-envelope-id", [{"content-type", "application/x-www-form-urlencoded"}],
             "q=%FF", 400, -32_700},
            {"not-acceptable-envelope-id",
             [{"content-type", "application/json"}, {"accept", "text/plain"}],
             ~s([{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}]), 406, nil}
          ] do
        assert {:ok, %{status: ^status}} =
                 Finch.build(:post, credentials.rpc_url, [{"x-request-id", id} | headers], body)
                 |> Finch.request(Lasso.Finch)

        assert_receive {:outcome,
                        %{
                          op_id: ^id,
                          scope: :envelope,
                          http_status: ^status,
                          error_code: ^code,
                          method: nil,
                          billable?: false
                        }},
                       1_000

        refute_receive {:outcome, %{op_id: ^id}}
      end
    end)
  end

  test "an item still queued at the batch cap keeps the capacity wire error and records its deadline" do
    with_fleet(fn fleet, credentials ->
      previous = Application.get_env(:lasso, :method_timeouts, %{})

      Application.put_env(
        :lasso,
        :method_timeouts,
        Map.merge(previous, %{@method => 70, "eth_getLogs" => 20_000})
      )

      on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)

      Fleet.script(fleet, "eth_getLogs", [], {:answer, []})
      Fleet.pace(fleet, 8_200)

      items =
        for index <- 0..3,
            do: %{
              jsonrpc: "2.0",
              method: "eth_getLogs",
              params: [%{"fromBlock" => "0x1", "toBlock" => "0x1"}],
              id: index
            }

      id = "queued-deadline-outcome-id"
      items = items ++ [%{jsonrpc: "2.0", method: @method, params: ["0x1", "latest"], id: 4}]

      assert %{status: 200, body: body} = post(credentials, id, Jason.encode!(items))
      assert {finished, [expired]} = Enum.split(Jason.decode!(body), 4)
      assert Enum.map(finished, & &1["result"]) == [[], [], [], []]

      assert %{"id" => 4, "error" => %{"code" => -32_005, "message" => message}} = expired
      assert message =~ "waited too long behind the others in its batch"

      assert_receive {:outcome,
                      %{
                        op_id: ^id,
                        batch_position: 4,
                        chain_id: 31_337,
                        ending: :deadline_expired,
                        attempts: 0,
                        error_code: -32_005
                      }},
                     1_000
    end)
  end

  test "a batch over the limit emits one envelope before expanding items" do
    with_fleet(fn _fleet, credentials ->
      id = "oversized-batch-envelope"
      requests = for n <- 0..100, do: %{jsonrpc: "2.0", method: "eth_chainId", params: [], id: n}
      assert %{status: 400, body: body} = post(credentials, id, Jason.encode!(requests))
      assert %{"error" => %{"code" => -32_600}, "id" => nil} = Jason.decode!(body)

      assert_receive {:outcome,
                      %{
                        op_id: ^id,
                        scope: :envelope,
                        method: nil,
                        item_count: nil,
                        batch_position: nil,
                        attempts: nil,
                        error_code: -32_600,
                        http_status: 400,
                        billable?: false
                      }},
                     1_000

      refute_receive {:outcome, %{op_id: ^id}}
    end)
  end

  test "a raising hook preserves raw HTTP single, HTTP batch and WebSocket replies" do
    assert_hook_failure(:error, fn -> raise "private callback payload" end)
  end

  test "an exiting hook preserves raw HTTP single, HTTP batch and WebSocket replies" do
    assert_hook_failure(:exit, fn -> exit("private callback payload") end)
  end

  test "a throwing hook preserves raw HTTP single, HTTP batch and WebSocket replies" do
    assert_hook_failure(:throw, fn -> throw("private callback payload") end)
  end

  test "a slow hook reports the time before its own reply" do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      durations = Settle.listen([:lasso, :rpc, :outcome, :hook])
      Application.put_env(:lasso, :outcome_callback, fn _ -> Process.sleep(40) end)
      started = System.monotonic_time()
      assert %{status: 200} = Rpc.call(credentials, @method, ["0x1", "latest"])
      replied = System.monotonic_time()

      {_, %{duration: duration}, %{result: :ok}} =
        Settle.event(durations, &(&1.ingress_transport == :http))

      assert System.convert_time_unit(duration, :native, :millisecond) >= 40
      assert replied - started >= duration
    end)
  end

  defp assert_hook_failure(kind, fail) do
    with_fleet(fn fleet, credentials ->
      Fleet.script(fleet, @method, [], {:answer, "0x1234"})
      failures = Settle.listen([:lasso, :rpc, :outcome, :hook, :failure])

      for {surface, transport, count} <- [{:single, :http, 1}, {:batch, :http, 2}, {:ws, :ws, 1}] do
        Application.delete_env(:lasso, :outcome_callback)
        expected = raw_reply(surface, credentials)
        Application.put_env(:lasso, :outcome_callback, fn _ -> fail.() end)

        log =
          ExUnit.CaptureLog.capture_log([level: :warning, metadata: [:error_kind]], fn ->
            assert raw_reply(surface, credentials) == expected
          end)

        assert length(Regex.scan(~r/RPC Outcome hook failed/, log)) == count
        assert log =~ "error_kind=#{inspect(kind)}"
        refute log =~ "private callback payload"

        for _ <- 1..count do
          assert {_, %{count: 1}, %{kind: ^kind, ingress_transport: ^transport}} =
                   Settle.event(failures, &(&1.ingress_transport == transport))
        end

        refute_receive {:surface, _, [:lasso, :rpc, :outcome, :hook, :failure], _, _}, 0
      end
    end)
  end

  defp raw_reply(:ws, credentials) do
    wire =
      credentials.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    try do
      Rpc.send!(wire, @method, ["0x1", "latest"], 1)
      reference = wire.reference
      assert_receive {:rpc_frame, ^reference, {:text, raw}}, 1_000
      raw
    after
      Rpc.close!(wire)
    end
  end

  defp raw_reply(surface, credentials) do
    item = %{jsonrpc: "2.0", method: @method, params: ["0x1", "latest"], id: 1}
    request = if surface == :batch, do: [item, %{item | id: 2}], else: item

    %{status: 200, body: raw} =
      post(credentials, "hook-failure-wire-check", Jason.encode!(request))

    raw
  end

  defp post(credentials, id, body) do
    {:ok, response} =
      Finch.build(
        :post,
        credentials.rpc_url,
        [{"content-type", "application/json"}, {"x-request-id", id}],
        body
      )
      |> Finch.request(Lasso.Finch)

    response
  end

  defp with_fleet(fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleet = Fleet.start!(self(), "outcome-#{unique}")
    tenant = Tenant.open!([fleet])

    try do
      fun.(fleet, Tenant.credentials(tenant))
    after
      Tenant.close!(tenant)
      Fleet.stop(fleet)
    end
  end
end
