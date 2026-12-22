defmodule Lasso.SharedBudgetMeasureTest do
  @moduledoc """
  Throwaway measurement through HTTP. Each case prints one `MEASURE669` line with, per
  traffic group, time to first success, answer kinds, and median and worst waits, plus
  the shared breaker's sampled states.
  """

  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @moduletag timeout: 900_000

  @call_params [%{"to" => "0x0000000000000000000000000000000000000001", "data" => "0x"}, "latest"]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]

      case Agent.get(opts[:modes], &Map.fetch!(&1, name)) do
        :down ->
          send_resp(conn, 503, "unavailable")

        :hang ->
          Process.sleep(30_000)
          send_resp(conn, 503, "unavailable")

        {:slow, latency_ms} ->
          Process.sleep(latency_ms)
          answer(conn, body, opts)

        :ok ->
          answer(conn, body, opts)
      end
    end

    defp answer(conn, body, opts) do
      tag = if opts[:name] == "a", do: "a", else: "b"

      result =
        case body["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_blockNumber" -> "0x1" <> tag
          "eth_call" -> "0x" <> tag <> tag
          _ -> opts[:name]
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
    end
  end

  for {affected, label} <- [{["a"], "one"}, {["a", "b"], "all"}],
      {mode, mode_label} <- [{{:slow, 1_300}, "slow 1.3 s"}, {:hang, "hung"}],
      {mix, mix_label} <- [{:profiles, "profile mix"}, {:methods, "method mix"}] do
    @tag affected: affected, mode: mode, mix: mix
    test "#{mode_label}, #{label} affected, #{mix_label}", ctx do
      env = start_env(["public", "testnet"], ["a", "b"])
      picker = picker(ctx.mix)
      open_circuits(env, ctx.affected, picker)
      set_modes(env, Map.new(ctx.affected, &{&1, ctx.mode}))
      report(ctx.test, env, run(env, 75_000, 50, picker))
    end
  end

  defp short, do: {"public", "eth_blockNumber", []}
  defp long, do: {"testnet", "eth_call", @call_params}
  defp picker(:profiles), do: fn n -> if(rem(n, 10) == 0, do: long(), else: short()) end

  defp picker(:methods) do
    fn n ->
      if rem(n, 2) == 0,
        do: {"public", "eth_call", @call_params},
        else: {"public", "eth_blockNumber", []}
    end
  end

  defp start_env(profiles, names) do
    previous_client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> Map.new(names, &{&1, :ok}) end}, id: :modes)

    for profile <- profiles do
      :ok =
        ChainHelper.put_chain(profile, chain, %{
          providers: [],
          head_policy: "off",
          monitoring: %{background_observations: false}
        })
    end

    upstreams =
      for {name, priority} <- Enum.with_index(names, 1) do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        url = "http://127.0.0.1:#{:ranch.get_port(ref)}"
        id = "measure-#{chain}-#{name}"

        for profile <- profiles do
          assert {:ok, ^id} =
                   Providers.add_provider(
                     profile,
                     chain,
                     %{id: id, name: name, priority: priority, url: url, subscribe_new_heads: false},
                     validate: false
                   )
        end

        %{name: name, ref: ref, id: id}
      end

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous_client)

      for profile <- profiles do
        for u <- upstreams, do: Providers.remove_provider(profile, chain, u.id)
        Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
        ChainHelper.remove_chain(profile, chain)
      end

      for u <- upstreams, do: Plug.Cowboy.shutdown(u.ref)
    end)

    instances =
      Map.new(upstreams, fn u ->
        {u.name, Enum.map(profiles, &Catalog.lookup_instance_id(&1, chain, u.id))}
      end)

    %{
      chain: chain,
      modes: modes,
      profiles: profiles,
      breakers: Map.new(instances, fn {name, [id | _]} -> {name, {id, :http}} end),
      shared?: Enum.all?(instances, fn {_, ids} -> length(Enum.uniq(ids)) == 1 end)
    }
  end

  defp open_circuits(env, affected, picker) do
    for n <- 1..4 do
      {profile, method, params} = picker.(n)
      assert %{"result" => _} = rpc(env.chain, profile, method, params)
    end

    set_modes(env, Map.new(affected, &{&1, :down}))

    opened =
      Enum.find_value(1..120, fn n ->
        {profile, method, params} = picker.(n)
        rpc(env.chain, profile, method, params)
        Process.sleep(50)
        Enum.all?(affected, &(CircuitBreaker.get_state(Map.fetch!(env.breakers, &1)).state == :open))
      end)

    assert opened
  end

  defp set_modes(env, modes) do
    modes = Map.new(modes, fn {name, mode} -> {to_string(name), mode} end)
    Agent.update(env.modes, &Map.merge(&1, modes))
  end

  defp run(env, window_ms, spacing_ms, picker) do
    started = now()
    sampler =
      Task.async(fn -> sample_states(Map.fetch!(env.breakers, "a"), started + window_ms, []) end)

    tasks =
      for n <- 1..div(window_ms, spacing_ms) do
        {profile, method, params} = picker.(n)

        task =
          Task.async(fn ->
            sent = now() - started
            response = rpc(env.chain, profile, method, params)
            wait = now() - started - sent
            {"#{profile} #{method}", sent, wait, classify(response), message(response)}
          end)

        Process.sleep(spacing_ms)
        task
      end

    %{calls: Task.await_many(tasks, 60_000), states: Task.await(sampler, 60_000), started: started}
  end

  defp report(name, env, %{calls: calls, states: states, started: started}) do
    groups =
      calls
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {group, mine} ->
        waits = mine |> Enum.map(&elem(&1, 2)) |> Enum.sort()

        first_ok =
          mine
          |> Enum.filter(fn {_, _, _, kind, _} -> match?({:ok, _}, kind) end)
          |> Enum.map(fn {_, sent, wait, _, _} -> sent + wait end)
          |> Enum.min(fn -> nil end)

        first_from_a =
          mine
          |> Enum.filter(fn {_, _, _, kind, _} -> kind == {:ok, "a"} end)
          |> Enum.map(fn {_, sent, wait, _, _} -> sent + wait end)
          |> Enum.min(fn -> nil end)

        kinds =
          Enum.frequencies_by(mine, fn {_, _, _, kind, _} ->
            case kind do
              {:ok, served} -> "ok #{served}"
              other -> Atom.to_string(other)
            end
          end)

        messages =
          mine
          |> Enum.reject(fn {_, _, _, kind, _} -> match?({:ok, _}, kind) end)
          |> Enum.frequencies_by(&elem(&1, 4))

        {group,
         %{
           requests: length(mine),
           first_success_ms: first_ok,
           first_success_from_a_ms: first_from_a,
           refusals: Enum.count(mine, fn {_, _, _, kind, _} -> kind == :refused end),
           kinds: kinds,
           waited_over_150ms: Enum.count(waits, &(&1 >= 150)),
           median_wait_ms: Enum.at(waits, div(length(waits), 2)),
           worst_wait_ms: List.last(waits),
           messages: messages
         }}
      end)
      |> Map.new()

    ordered = Enum.reverse(states)
    runs = Enum.chunk_by(ordered, &elem(&1, 1))

    IO.puts(
      "MEASURE669 " <>
        inspect(
          %{
            case: to_string(name),
            shared_breaker: env.shared?,
            a_first_closed_ms:
              Enum.find_value(ordered, fn {at, state} -> state == :closed and at - started end),
            a_entries_into_open: Enum.count(runs, fn [{_, state} | _] -> state == :open end),
            a_share_of_samples:
              ordered
              |> Enum.frequencies_by(&elem(&1, 1))
              |> Map.new(fn {state, n} -> {state, Float.round(n / max(length(ordered), 1), 2)} end),
            groups: groups
          },
          limit: :infinity,
          printable_limit: :infinity
        )
    )
  end

  defp sample_states(id, deadline, acc) do
    if now() >= deadline do
      acc
    else
      state =
        try do
          CircuitBreaker.get_state(id).state
        catch
          _, _ -> :unknown
        end

      Process.sleep(20)
      sample_states(id, deadline, [{now(), state} | acc])
    end
  end

  defp classify(%{"result" => "0x1" <> tag}), do: {:ok, tag}
  defp classify(%{"result" => "0x" <> tag}), do: {:ok, String.first(tag)}
  defp classify(%{"result" => other}), do: {:ok, inspect(other)}

  defp classify(response) do
    if refused?(response), do: :refused, else: :error
  end

  defp message(%{"error" => %{"message" => message}}),
    do: String.replace(message, ~r/\d+/, "N")

  defp message(%{"result" => _}), do: "ok"
  defp message(other), do: inspect(other)

  defp refused?(%{"error" => %{"message" => message}}),
    do: String.contains?(message, "circuits open")

  defp refused?(_response), do: false

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, profile, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/#{profile}/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      })

    case Finch.build(:post, url, [{"content-type", "application/json"}], body)
         |> Finch.request(Lasso.Finch, receive_timeout: 15_000) do
      {:ok, %{body: body}} ->
        case Jason.decode(body) do
          {:ok, decoded} -> decoded
          _ -> %{"error" => %{"message" => "undecodable"}}
        end

      {:error, reason} ->
        %{"error" => %{"message" => "client " <> inspect(reason)}}
    end
  end
end
