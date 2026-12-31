defmodule Lasso.RPC.Transport.HTTP.FinchDispatchTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Transport.HTTP.DispatchTracker
  alias Lasso.Core.Transport.AttemptProtocol
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.RPC.PreparedRequest
  alias Lasso.RPC.Transport.HTTP.Client.Finch, as: FinchClient
  alias Lasso.RPC.Transports.HTTP

  @finch_name __MODULE__.Client

  setup do
    start_supervised!(
      {Finch, name: @finch_name, pools: %{:default => [size: 1, count: 1, protocols: [:http1]]}}
    )

    :ok
  end

  test "request encoding failure aborts before connection and returns a typed client error" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()

    acceptor =
      spawn(fn ->
        result = :gen_tcp.accept(listener, 250)
        send(test_pid, {:accept_result, result})
      end)

    assert {:error, {:encode_error, _reason}} =
             FinchClient.request(
               %{url: "http://127.0.0.1:#{port}"},
               "eth_call",
               [self()],
               timeout: 100,
               finch_name: @finch_name
             )

    assert_receive {:accept_result, {:error, :timeout}}, 1_000
    refute Process.alive?(acceptor)
    :ok = :gen_tcp.close(listener)
  end

  test "invalid request URL aborts before pool checkout" do
    assert {:error, {:request_build_error, _reason}} =
             FinchClient.request(
               %{url: "not a URL"},
               "eth_blockNumber",
               [],
               timeout: 100,
               finch_name: @finch_name
             )
  end

  test "prepared requests send the existing encoded binary unchanged" do
    request = %{
      "jsonrpc" => "2.0",
      "method" => "eth_blockNumber",
      "params" => [],
      "id" => "client"
    }

    assert {:ok, prepared} = PreparedRequest.new(request, "lasso-finch-prepared")

    assert {:ok, {:raw, raw}} =
             FinchClient.request_prepared(
               %{url: "http://example.invalid"},
               prepared,
               timeout: 100,
               request_fun: fn finch_request, _name, _options ->
                 assert finch_request.body === prepared.encoded
                 assert :erts_debug.same(finch_request.body, prepared.encoded)

                 {:ok,
                  %Finch.Response{
                    status: 200,
                    body: ~s({"jsonrpc":"2.0","id":"lasso-finch-prepared","result":"0x1"})
                  }}
               end
             )

    assert raw =~ "lasso-finch-prepared"
  end

  test "prepared providers reuse immutable URL and header work" do
    provider = %{
      url: "http://example.invalid/rpc?network=mainnet",
      headers: %{"x-tenant" => "tenant-a"}
    }

    prepared_provider = FinchClient.prepare_provider(provider)
    template = prepared_provider.lasso_finch_template

    assert template.scheme == :http
    assert template.host == "example.invalid"
    assert template.path == "/rpc"
    assert template.query == "network=mainnet"
    assert {"x-tenant", "tenant-a"} in template.headers

    request = %{
      "jsonrpc" => "2.0",
      "method" => "eth_blockNumber",
      "params" => [],
      "id" => "client"
    }

    assert {:ok, prepared} = PreparedRequest.new(request, "lasso-finch-template")

    assert {:ok, {:raw, _raw}} =
             FinchClient.request_prepared(
               prepared_provider,
               prepared,
               timeout: 100,
               request_fun: fn finch_request, _name, _options ->
                 assert finch_request.body === prepared.encoded
                 assert finch_request.scheme == template.scheme
                 assert finch_request.host == template.host
                 assert finch_request.path == template.path
                 assert finch_request.query == template.query

                 {:ok,
                  %Finch.Response{
                    status: 200,
                    body: ~s({"jsonrpc":"2.0","id":"lasso-finch-template","result":"0x1"})
                  }}
               end
             )
  end

  test "HTTP channels retain canonical config beside the prepared request template" do
    original_client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, FinchClient)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, original_client)
    end)

    provider = %{
      id: "prepared-channel",
      url: "http://example.invalid/rpc",
      headers: %{"x-tenant" => "tenant-a"}
    }

    assert {:ok, channel} = HTTP.open(provider, provider_id: provider.id)
    assert channel.config === provider
    assert %Finch.Request{} = channel.request_config.lasso_finch_template
    assert {"x-tenant", "tenant-a"} in channel.request_config.lasso_finch_template.headers
  end

  test "connection classification preserves error returns and never changes send certainty" do
    for reason <- [
          :timeout,
          :econnrefused,
          :econnreset,
          :closed,
          :nxdomain,
          :emfile,
          :enfile,
          :eaddrnotavail,
          :enobufs,
          :system_limit
        ],
        state <- [:not_started, :started, :confirmed] do
      error = %Finch.TransportError{reason: reason}

      returned =
        FinchClient.request(%{url: "http://example.invalid"}, "eth_sendRawTransaction", [],
          request_fun: fn _, _, _ -> {:error, error} end
        )

      context = attempt_context()

      assert ^returned =
               FinchClient.request(%{url: "http://example.invalid"}, "eth_sendRawTransaction", [],
                 attempt_dispatch: context,
                 request_fun: fn request, _, _ ->
                   if state != :not_started,
                     do: :telemetry.execute([:finch, :send, :start], %{}, %{request: request})

                   if state == :confirmed,
                     do: :telemetry.execute([:finch, :send, :stop], %{}, %{request: request})

                   {:error, error}
                 end
               )

      snapshot = AttemptProtocol.close(context)
      assert {:ok, terminal} = AttemptProtocol.take_terminal_candidate(context)

      if state == :not_started do
        assert snapshot.certainty == :not_dispatched

        expected =
          if reason in [:timeout, :econnrefused, :econnreset, :closed, :nxdomain],
            do: :connect_failure,
            else: :local

        assert terminal.kind == :predispatch_failure
        assert terminal.reason == expected
      else
        assert terminal.kind == :transport_failure

        assert terminal.certainty ==
                 if(state == :confirmed, do: :dispatched, else: :indeterminate)
      end
    end
  end

  test "predispatch Finch failure is proven only while the tracker remains authoritative" do
    context = attempt_context()

    assert {:error, {:network_error, _message}} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               timeout: 100,
               attempt_dispatch: context,
               request_fun: fn _request, _name, _options ->
                 {:error, %Finch.TransportError{reason: :econnrefused}}
               end
             )

    assert %{certainty: :not_dispatched} = AttemptProtocol.close(context)

    assert {:ok, %{kind: :predispatch_failure, reason: :connect_failure}} =
             AttemptProtocol.take_terminal_candidate(context)
  end

  test "send start followed by handler loss and timeout remains indeterminate" do
    context = attempt_context()

    assert {:error, :timeout} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               timeout: 100,
               attempt_dispatch: context,
               request_fun: fn request, _name, _options ->
                 :telemetry.execute([:finch, :send, :start], %{}, %{request: request})
                 :ok = :telemetry.detach("lasso-finch-dispatch-tracker")
                 {:error, %Finch.TransportError{reason: :timeout}}
               end
             )

    assert %{certainty: :indeterminate} = AttemptProtocol.close(context)

    assert {:ok, %{kind: :transport_failure, certainty: :indeterminate, reason: :timeout}} =
             AttemptProtocol.take_terminal_candidate(context)

    assert :ok = DispatchTracker.audit_now()
    assert DispatchTracker.ready?()
  end

  test "missing tracker at the Finch boundary prevents a false not-dispatched claim" do
    context = attempt_context()

    assert {:error, {:network_error, _message}} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               timeout: 100,
               attempt_dispatch: context,
               request_fun: fn _request, _name, _options ->
                 :ok = :telemetry.detach("lasso-finch-dispatch-tracker")
                 {:error, %Finch.TransportError{reason: :closed}}
               end
             )

    assert %{certainty: :indeterminate} = AttemptProtocol.close(context)

    assert {:ok, %{kind: :transport_failure, certainty: :indeterminate, reason: :closed}} =
             AttemptProtocol.take_terminal_candidate(context)

    assert :ok = DispatchTracker.audit_now()
  end

  test "deadline options preserve one exact remaining budget without clamping" do
    test_pid = self()

    assert {:error, {:local_capacity_rejection, :pool_unavailable}} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               deadline_us: 10_000,
               monotonic_now_fun: fn -> 3_001 end,
               request_fun: fn _request, _name, options ->
                 send(test_pid, {:request_options, options})
                 {:error, %Finch.Error{reason: :pool_unavailable}}
               end
             )

    assert_receive {:request_options, [pool_timeout: 6, receive_timeout: 6, request_timeout: 6]}

    assert {:error, {:local_capacity_rejection, :deadline}} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               deadline_us: 10_000,
               monotonic_now_fun: fn -> 9_001 end,
               request_fun: fn _request, _name, _options ->
                 send(test_pid, :expired_request_ran)
                 {:ok, %Finch.Response{status: 200, body: "{}"}}
               end
             )

    refute_receive :expired_request_ran
  end

  test "deadline recheck after receipt prevents entering Finch" do
    test_pid = self()
    context = attempt_context()
    counter = :counters.new(1, [])

    monotonic_now = fn ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 1, do: 3_001, else: 10_000
    end

    assert {:error, {:local_capacity_rejection, :deadline}} =
             FinchClient.request(
               %{url: "http://example.invalid"},
               "eth_blockNumber",
               [],
               deadline_us: 10_000,
               attempt_dispatch: context,
               monotonic_now_fun: monotonic_now,
               request_fun: fn _request, _name, _options ->
                 send(test_pid, :deadline_recheck_request_ran)
                 {:ok, %Finch.Response{status: 200, body: "{}"}}
               end
             )

    assert %{certainty: :not_dispatched} = AttemptProtocol.close(context)
    assert {:ok, %{kind: :predispatch_failure}} = AttemptProtocol.take_terminal_candidate(context)
    refute_receive :deadline_recheck_request_ran
  end

  test "one adapter call performs one physical HTTP send" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()
    context = attempt_context()
    response_body = ~s({"jsonrpc":"2.0","id":"physical-one","result":"0x1"})

    server =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 1_000)
        {:ok, request, remainder} = receive_http_request(socket, "")
        send(test_pid, {:physical_request, request, remainder})

        response =
          "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(response_body)}\r\n" <>
            "connection: keep-alive\r\n\r\n" <> response_body

        :ok = :gen_tcp.send(socket, response)
        send(test_pid, {:after_response_bytes, :gen_tcp.recv(socket, 0, 100)})
        :gen_tcp.close(socket)
      end)

    server_monitor = Process.monitor(server)

    assert {:ok, {:raw, ^response_body, lease}} =
             FinchClient.request(
               %{url: "http://127.0.0.1:#{port}"},
               "eth_blockNumber",
               [],
               request_id: "physical-one",
               timeout: 1_000,
               finch_name: @finch_name,
               attempt_dispatch: context
             )

    assert :ok = UpstreamAdmission.release(lease, :test_consumed)

    assert %{
             certainty: :dispatched,
             started_at_us: started_at_us,
             confirmed_at_us: confirmed_at_us
           } =
             AttemptProtocol.close(context)

    assert is_integer(started_at_us)
    assert is_integer(confirmed_at_us)
    assert confirmed_at_us >= started_at_us

    assert_receive {:physical_request, request, ""}, 1_000
    assert length(:binary.matches(request, "POST ")) == 1
    assert_receive {:after_response_bytes, result}, 1_000
    assert result in [{:error, :timeout}, {:error, :closed}]

    assert_receive {:DOWN, ^server_monitor, :process, ^server, :normal}, 1_000
    :ok = :gen_tcp.close(listener)
  end

  test "a real checkout preserves confirmed-send evidence after the upstream closes" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()
    context = attempt_context()

    server =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 1_000)
        {:ok, _request, _remainder} = receive_http_request(socket, "")
        send(test_pid, :upstream_received_send)
        :gen_tcp.close(socket)
      end)

    assert {:error, _reason} =
             FinchClient.request(
               %{url: "http://127.0.0.1:#{port}"},
               "eth_blockNumber",
               [],
               request_id: "confirmed-close",
               timeout: 1_000,
               finch_name: @finch_name,
               attempt_dispatch: context
             )

    assert_receive :upstream_received_send, 1_000
    assert %{certainty: :dispatched} = AttemptProtocol.close(context)

    assert {:ok, %{kind: :transport_failure, certainty: :dispatched, reason: :closed}} =
             AttemptProtocol.take_terminal_candidate(context)

    :gen_tcp.close(listener)
    Process.exit(server, :kill)
  end

  test "a real connection refusal remains proven predispatch" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    context = attempt_context()

    assert {:error, _reason} =
             FinchClient.request(
               %{url: "http://127.0.0.1:#{port}"},
               "eth_blockNumber",
               [],
               timeout: 500,
               finch_name: @finch_name,
               attempt_dispatch: context
             )

    assert %{certainty: :not_dispatched} = AttemptProtocol.close(context)
    assert {:ok, %{kind: :predispatch_failure}} = AttemptProtocol.take_terminal_candidate(context)
  end

  test "a killed receive-timeout checkout retains its confirmed send" do
    assert {{:error, :timeout},
            {:ok, %{kind: :transport_failure, certainty: :dispatched, reason: :timeout}}} =
             request_held_past_deadline(50)
  end

  # The deadline covers connecting and sending too, so on a slow machine it can end the request
  # before the send is confirmed. That attempt proves nothing here, and the next one gets twice
  # the time. A confirmed send must have reached the upstream.
  defp request_held_past_deadline(timeout_ms) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()
    context = attempt_context()

    server = fn ->
      with {:ok, socket} <- :gen_tcp.accept(listener),
           {:ok, _request, _remainder} <- receive_http_request(socket, "") do
        send(test_pid, {:upstream_held_response, port})
        Process.sleep(:infinity)
      end
    end

    start_supervised!({Task, server}, id: listener)

    result =
      FinchClient.request(
        %{url: "http://127.0.0.1:#{port}"},
        "eth_blockNumber",
        [],
        timeout: timeout_ms,
        finch_name: @finch_name,
        attempt_dispatch: context
      )

    %{certainty: certainty} = AttemptProtocol.close(context)
    terminal = AttemptProtocol.take_terminal_candidate(context)
    if certainty == :dispatched, do: assert_receive({:upstream_held_response, ^port}, 5_000)

    stop_supervised(listener)
    :gen_tcp.close(listener)

    cond do
      certainty == :dispatched -> {result, terminal}
      timeout_ms < 3_200 -> request_held_past_deadline(timeout_ms * 2)
      true -> flunk("no send was confirmed in #{timeout_ms} ms: #{inspect({result, terminal})}")
    end
  end

  defp receive_http_request(socket, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {header_end, 4} ->
        body_start = header_end + 4
        headers = binary_part(acc, 0, body_start)
        content_length = content_length(headers)

        if byte_size(acc) >= body_start + content_length do
          request_size = body_start + content_length
          request = binary_part(acc, 0, request_size)
          remainder = binary_part(acc, request_size, byte_size(acc) - request_size)
          {:ok, request, remainder}
        else
          receive_more(socket, acc)
        end

      :nomatch ->
        receive_more(socket, acc)
    end
  end

  defp attempt_context do
    AttemptProtocol.new_context(
      self(),
      make_ref(),
      System.monotonic_time(:microsecond) + 5_000_000
    )
  end

  defp receive_more(socket, acc) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, bytes} -> receive_http_request(socket, acc <> bytes)
      error -> error
    end
  end

  defp content_length(headers) do
    [_, value] = Regex.run(~r/content-length:\s*(\d+)/i, headers)
    String.to_integer(value)
  end
end
