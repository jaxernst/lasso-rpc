defmodule Lasso.Integration.HedgedReadRefusalTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag timeout: 20_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.Testing.ChainHelper

  @endpoint LassoWeb.Endpoint
  @pinned ["0x0000000000000000000000000000000000000001", "0x1"]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    # "first" finds the block missing after 900 ms and "second" at once, "fails" fails after
    # 900 ms and "hangs" answers after 3 s; any other provider answers.
    def call(conn, _opts) do
      {:ok, bytes, conn} = read_body(conn)
      request = Jason.decode!(bytes)
      [chain, provider] = conn.path_info

      case :persistent_term.get({__MODULE__, chain}, nil) do
        nil -> :ok
        observer -> send(observer, {:upstream_call, provider, request["method"]})
      end

      reply =
        case {request["method"], provider} do
          {"eth_chainId", _} ->
            %{result: "0x" <> Integer.to_string(String.to_integer(chain), 16)}

          {"eth_blockNumber", _} ->
            %{result: "0x64"}

          {"eth_getBalance", "first"} ->
            Process.sleep(900)
            %{error: %{code: -32_000, message: "header not found"}}

          {"eth_getBalance", "second"} ->
            %{error: %{code: -32_000, message: "header not found"}}

          {"eth_getBalance", "fails"} ->
            Process.sleep(900)
            %{error: %{code: -32_000, message: "internal error"}}

          {"eth_getBalance", "hangs"} ->
            Process.sleep(3_000)
            %{result: "0x1"}

          _ ->
            %{result: "0x1"}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: request["id"]}, reply)))
    end
  end

  # Denies dispatch to a provider `deny_dispatch_after/2` names once its time has come.
  defmodule DeniesAfter do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        {at, denied} ->
          if System.monotonic_time(:millisecond) >= at do
            :atomics.add(denied, 1, 1)
            {:deny, 100, :test_capacity}
          else
            {:ok, nil}
          end

        nil ->
          {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  setup do
    ref = {__MODULE__, System.unique_integer([:positive])}

    start_supervised!(
      Plug.Cowboy.child_spec(scheme: :http, plug: Upstream, options: [port: 0, ref: ref])
    )

    old = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, old) end)
    %{port: :ranch.get_port(ref)}
  end

  # The retry sent beside the first attempt finds the third provider's request budget spent and
  # keeps the provider without sending to it. The budget refills 500 ms after the drain, before
  # the first attempt ends at 900 ms, where the serial walk sends to it, and it answers.
  test "a retry beside an attempt in flight keeps a provider its request budget refuses", c do
    chain = chain(c.port, ~w(first second third), %{"third" => 2})
    observe_upstream(chain)
    observe_budget_refusals(Catalog.lookup_instance_id("public", chain, "third"))

    assert %{"result" => "0x1"} = rpc("/rpc/provider/third/#{chain}", "eth_getBalance", @pinned)
    response = rpc("/rpc/priority/#{chain}", "eth_getBalance", @pinned)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "third"
    assert balance_calls() == %{"first" => 1, "second" => 1, "third" => 2}
    refute_received {:budget_refused, _instance}
  end

  # Seven providers with their request budgets drained sit between a first provider that fails
  # at 900 ms and one that hangs. The hedge passes each over before its attempt is activated, so
  # it gives back its admission, and by its turn its dispatch capacity is gone, so the walk drops
  # it there. Each counts once toward the read's 16 admissions, and the walk reaches the tenth.
  test "a long list with seven budgets spent at the hedge reaches its last provider", c do
    spent = for n <- 1..7, do: "spent-#{n}"
    chain = chain(c.port, ["fails"] ++ spent ++ ["hangs", "last"], Map.new(spent, &{&1, 1}))
    observe_upstream(chain)

    for provider <- spent do
      path = "/rpc/provider/#{provider}/#{chain}"
      assert %{"result" => "0x1"} = rpc(path, "eth_getBalance", @pinned)
    end

    denied = deny_dispatch_after(spent, 500)
    response = rpc("/rpc/priority/#{chain}", "eth_getBalance", @pinned)

    assert %{"result" => "0x1"} = response
    assert response["lasso_meta"]["selected_provider"]["id"] == "last"
    assert Enum.map(spent, &:atomics.get(Map.fetch!(denied, &1), 1)) == List.duplicate(1, 7)
    calls = balance_calls()
    assert Enum.map(spent, &calls[&1]) == List.duplicate(1, 7)
    assert Map.take(calls, ~w(fails hangs last)) == %{"fails" => 1, "hangs" => 1, "last" => 1}
  end

  defp deny_dispatch_after(providers, after_ms) do
    at = System.monotonic_time(:millisecond) + after_ms
    original = Application.get_env(:lasso, :provider_capacity)
    Application.put_env(:lasso, :provider_capacity, DeniesAfter)

    on_exit(fn ->
      for provider <- providers, do: :persistent_term.erase({DeniesAfter, provider})

      if original,
        do: Application.put_env(:lasso, :provider_capacity, original),
        else: Application.delete_env(:lasso, :provider_capacity)
    end)

    Map.new(providers, fn provider ->
      denied = :atomics.new(1, [])
      :persistent_term.put({DeniesAfter, provider}, {at, denied})
      {provider, denied}
    end)
  end

  defp observe_budget_refusals(instance) do
    handler = {__MODULE__, make_ref()}
    observer = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :upstream_admission, :rejected],
        fn _event, _measurements, metadata, _config ->
          if metadata.reason == :upstream_request_budget and
               metadata.upstream_instance_id == instance,
             do: send(observer, {:budget_refused, instance})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp balance_calls do
    Stream.repeatedly(fn ->
      receive do
        {:upstream_call, provider, "eth_getBalance"} -> provider
      after
        50 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.frequencies()
  end

  defp rpc(path, method, params) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      path <> "?include_meta=body",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> json_response(200)
  end

  defp observe_upstream(chain) do
    key = {Upstream, Integer.to_string(chain)}
    :persistent_term.put(key, self())
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  # Providers in priority order; a provider given a rate has a request budget of that many
  # requests a second with a burst of one.
  defp chain(port, providers, rates) do
    chain = 8_400_000 + System.unique_integer([:positive])
    url = &"http://127.0.0.1:#{port}/#{chain}/#{&1}"

    providers =
      for {id, priority} <- Enum.with_index(providers, 1) do
        provider = %{id: id, name: id, priority: priority, url: url.(id)}

        case rates do
          %{^id => rate} ->
            Map.put(provider, :request_budget, %{requests_per_second: rate, burst: 1})

          _none ->
            provider
        end
      end

    :ok =
      ChainHelper.put_chain("public", chain, %{
        chain_id: chain,
        name: "Hedged read refusal",
        monitoring: %{background_observations: false},
        providers: providers
      })

    instances = Enum.map(Catalog.get_profile_providers("public", chain), & &1.instance_id)
    Enum.each(instances, &CircuitBreaker.close({&1, :http}))

    on_exit(fn ->
      ChainHelper.remove_chain("public", chain)
      Catalog.build_from_config()
      Enum.each(instances, &InstanceState.clear/1)
    end)

    chain
  end
end
