defmodule Lasso.BackupRefusalMeasureTest do
  @moduledoc """
  Throwaway measurement, not for merge. P, B1 and B2 answer head polls. One request fails on
  all three with JSON-RPC -32603, every 300 ms, for the whole run. Good reads arrive every
  100 ms and P serves them, so the backups see only the failing request and the polls. After
  both backups open, or after 8 s if they never do, P starts returning 500 to everything.
  Prints how many good reads Lasso refused after that, over what window, and when service
  became normal.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @poll_ms 1_000
  @good_gap_ms 100
  @bad_gap_ms 300
  @warmup_cap_ms 8_000
  @after_ms 8_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      down? = Agent.get(opts[:modes], &Map.fetch!(&1, name)) == :down
      bad? = body["params"] == ["bad"]
      send(opts[:test_pid], {:hit, name, body["method"], bad?})

      case {body["method"], down?, bad?} do
        {"eth_chainId", _down?, _bad?} ->
          reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))

        {_method, true, _bad?} ->
          send_resp(conn, 500, "internal error")

        {"web3_clientVersion", false, true} ->
          error = %{code: -32_603, message: "boom"}
          send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], error: error}))

        {"web3_clientVersion", false, false} ->
          reply(conn, body, name)

        {_method, false, _bad?} ->
          reply(conn, body, "0x3")
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  setup do
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    names = ["p", "b1", "b2"]
    modes = start_supervised!({Agent, fn -> Map.new(names, &{&1, :ok}) end}, id: :modes)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test_pid = self()

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{
          http_heads_interval_ms: @poll_ms,
          chain_identity_interval_ms: 600_000,
          subscribe_new_heads: false
        }
      })

    upstreams =
      for {name, priority} <- Enum.with_index(names, 1) do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, test_pid: test_pid]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        id = "refusal-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
                     background_observations: true,
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, id: id}
      end

    names_by_instance =
      Map.new(Enum.zip(upstreams, names), fn {u, name} ->
        {Catalog.lookup_instance_id("public", chain, u.id), name}
      end)

    handler = "refusal-#{chain}"

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :open],
        fn _event, _measurements, meta, _config ->
          name = names_by_instance[meta.instance_id]
          if name && meta.transport == :http, do: send(test_pid, {:opened, name, now()})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)

      for u <- upstreams do
        Providers.remove_provider(chain, u.id)
        Plug.Cowboy.shutdown(u.ref)
      end

      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    %{chain: chain, modes: modes}
  end

  for run <- 1..3 do
    @tag timeout: 60_000, run: run
    test "measure refused reads after the primary fails, run #{run}", ctx do
      assert %{"result" => "p"} = rpc(ctx.chain, [])
      start = now()
      stop_at = start + @warmup_cap_ms + @after_ms + 2_000
      bad = Task.async(fn -> loop(ctx.chain, ["bad"], @bad_gap_ms, stop_at, []) end)
      good = Task.async(fn -> loop(ctx.chain, [], @good_gap_ms, stop_at, []) end)

      opened = await_backups_open(MapSet.new(), start + @warmup_cap_ms)
      down_at = now()
      Agent.update(ctx.modes, &Map.put(&1, "p", :down))
      Process.sleep(@after_ms)

      good_results = Task.await(good, 30_000)
      bad_results = Task.await(bad, 30_000)
      after_down = for {at, result} <- good_results, at >= down_at, do: {at - down_at, result}
      refused = for {at, {:error, _message}} <- after_down, do: at

      normal_from =
        after_down
        |> Enum.reverse()
        |> Enum.take_while(fn {_at, result} -> match?({:ok, _name}, result) end)
        |> List.last()
        |> case do
          {at, _result} -> at
          nil -> nil
        end

      messages = for {_at, {:error, message}} <- after_down, uniq: true, do: message

      {bad_hits, opens_after} = drain(%{}, [], down_at)

      IO.puts(
        "REFUSAL_MEASURE run=#{ctx.run} " <>
          "backups_opened=#{inspect(Enum.sort(MapSet.to_list(opened)))} " <>
          "opened_by_ms=#{down_at - start} good_after=#{length(after_down)} " <>
          "refused=#{length(refused)} first_refused_ms=#{inspect(List.first(refused))} " <>
          "last_refused_ms=#{inspect(List.last(refused))} " <>
          "normal_from_ms=#{inspect(normal_from)} " <>
          "bad_requests=#{length(bad_results)} bad_hits=#{inspect(bad_hits)} " <>
          "opens_after_down=#{inspect(Enum.reverse(opens_after))} " <>
          "refusal_messages=#{inspect(Enum.take(messages, 3))}"
      )
    end
  end

  defp await_backups_open(opened, deadline) do
    if MapSet.size(opened) == 2 do
      opened
    else
      receive do
        {:opened, name, _at} when name in ["b1", "b2"] ->
          await_backups_open(MapSet.put(opened, name), deadline)
      after
        max(deadline - now(), 0) -> opened
      end
    end
  end

  defp drain(bad_hits, opens, down_at) do
    receive do
      {:hit, name, "web3_clientVersion", true} ->
        drain(Map.update(bad_hits, name, 1, &(&1 + 1)), opens, down_at)

      {:hit, _name, _method, _bad?} ->
        drain(bad_hits, opens, down_at)

      {:opened, name, at} ->
        drain(bad_hits, [{name, at - down_at} | opens], down_at)
    after
      0 -> {bad_hits, opens}
    end
  end

  defp loop(chain, params, gap_ms, stop_at, acc) do
    if now() >= stop_at do
      Enum.reverse(acc)
    else
      at = now()

      result =
        case rpc(chain, params) do
          %{"result" => name} -> {:ok, name}
          %{"error" => error} -> {:error, error["message"]}
        end

      Process.sleep(max(gap_ms - (now() - at), 0))
      loop(chain, params, gap_ms, stop_at, [{at, result} | acc])
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: "web3_clientVersion",
        params: params
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end
end
