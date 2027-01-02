defmodule Lasso.Integration.LogGapTest do
  @moduledoc """
  `verify_logs: light` over HTTP: `eth_getLogs` answers looked at beside held block headers, served
  by local fake upstreams that count every call.
  """
  use ExUnit.Case, async: false

  import Bitwise

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers

  alias Lasso.RPC.{
    AttemptProjection,
    LogEvidence,
    RequestOptions,
    RequestPipeline,
    Response,
    TransportRegistry
  }

  alias Lasso.Test.{CircuitBreakerHelper, Eventually}
  alias Lasso.Testing.{ChainHelper, Headers}

  @moduletag :integration

  @address "0x" <> String.duplicate("aa", 20)
  @topic "0x" <> String.duplicate("11", 32)
  @other "0x" <> String.duplicate("dd", 32)
  @tip 0x1234567

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      %{"id" => id, "method" => method, "params" => params} = Jason.decode!(body)

      reply =
        case method do
          "eth_chainId" ->
            "0x" <> Integer.to_string(opts[:chain], 16)

          "eth_getLogs" ->
            send(opts[:observer], {:asked, opts[:name]})
            opts[:logs].(hd(params))

          method when method in ["eth_blockNumber", "eth_syncing"] ->
            "0x" <> Integer.to_string(opts[:head], 16)

          method ->
            send(opts[:observer], {:asked, opts[:name], method})
            nil
        end

      body =
        case reply do
          {:error, message} -> %{error: %{code: -32_000, message: message}}
          {:raw, json} -> %{result: Jason.Fragment.new(json)}
          result -> %{result: result}
        end

      status = if reply == :unavailable, do: 503, else: 200
      send_resp(conn, status, Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: id}, body)))
    end
  end

  # The same provider over a WebSocket, with its `newHeads` feed.
  defmodule Socket do
    def init(req, state), do: {:cowboy_websocket, req, state}
    def websocket_init(state), do: {:ok, state}

    def websocket_handle({:text, raw}, state) do
      %{"id" => id, "method" => method, "params" => params} = Jason.decode!(raw)

      result =
        case method do
          "eth_chainId" ->
            "0x" <> Integer.to_string(state.chain, 16)

          "eth_getLogs" ->
            send(state.observer, {:asked, state.name})
            state.logs.(hd(params))

          "eth_subscribe" ->
            send(state.observer, {:subscribed, self()})
            "heads"

          _method ->
            true
        end

      {:reply, {:text, Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info({:head, header}, state) do
      params = %{subscription: "heads", result: header}
      head = %{jsonrpc: "2.0", method: "eth_subscription", params: params}
      {:reply, {:text, Jason.encode!(head)}, state}
    end

    def websocket_info(:drop, state), do: {:stop, state}
    def websocket_info(_message, state), do: {:ok, state}
  end

  setup do
    chain = 750_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test = self()

    observe([:lasso, :rpc, :log_gap], fn measurements, metadata ->
      if metadata.chain_id == chain, do: send(test, {:looked, measurements, metadata})
    end)

    observe([:lasso, :rpc, :request, :terminal], fn _measurements, metadata ->
      if metadata.chain_id == chain, do: send(test, {:ended, metadata})
    end)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = put_chain(chain, "light")
    HeldHeaders.at(chain, 0)
    %{chain: chain, tip: header(@tip, [log()])}
  end

  describe "the first provider left out the newest block's logs" do
    for {label, width} <- [{"a one-block", 1}, {"a 100-block", 100}] do
      test "#{label} search is answered by the one other operator asked", %{
        chain: chain,
        tip: tip
      } do
        older = if unquote(width) > 1, do: [row(header(@tip - 50, []), log())], else: []
        whole = older ++ [row(tip, log())]
        add_upstreams(chain, [{"a", older}, {"b", whole}, {"c", whole}])
        hold(chain, "a", tip)

        response = get_logs(chain, unquote(width))
        assert response["result"] == whole
        assert response["lasso_meta"]["selected_provider"]["id"] == "b"
        assert response["lasso_meta"]["candidate_providers"] == ["a:http", "b:http"]

        # The reply names the block that was added and whose header showed it, and claims no proof.
        assert %{
                 "completeness" => "unverified",
                 "bloom_check" => "replaced",
                 "bloom_reason" => nil,
                 "bloom_blocks" => [
                   %{"number" => @tip, "hash" => hash, "header_provider" => "a"}
                 ]
               } = response["lasso_meta"]["log_check"]

        assert hash == tip["hash"]
        assert_looked("a", :replaced, :none, true)
        assert asked() == %{"a" => 1, "b" => 1}
      end
    end

    # Providers put different fields in a log. They count only on a row both answers have.
    test "a row the first has is the same with its fields in another order", %{
      chain: chain,
      tip: tip
    } do
      older = Map.put(row(header(@tip - 50, []), log()), "blockTimestamp", "0x65")
      added = Map.merge(row(tip, log()), %{"blockTimestamp" => "0x66", "extra" => [1]})
      reversed = older |> Enum.sort(:desc) |> Jason.OrderedObject.new() |> Jason.encode!()
      assert Jason.decode!(reversed) == older
      assert reversed != Jason.encode!(older)
      second = {:raw, "[" <> reversed <> "," <> Jason.encode!(added) <> "]"}
      add_upstreams(chain, [{"a", [older]}, {"b", second}])
      hold(chain, "a", tip)

      assert get_logs(chain, 100)["result"] == [older, added]
      assert_looked("a", :replaced, :none, true)
    end

    # "c" has the only open channel and comes first, but its circuit would refuse the question.
    test "and a provider on a half-open circuit is passed over for one with no open channel", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      CircuitBreakerHelper.put_cooldown(50)
      :ok = put_chain(chain, "light", %{background_observations: false})
      add_upstreams(chain, [{"a", []}, {"c", whole}, {"d", whole}])
      hold(chain, "a", tip)
      open(chain, ["a", "c"])
      unopened(chain, %{"d" => 0})
      circuit = {instance(chain, "c"), :http}
      CircuitBreaker.open(circuit)
      Eventually.assert_eventually(fn -> state(circuit) == :half_open end)
      assert trials(circuit) == 0

      assert get_logs(chain, 1)["result"] == whole
      assert_looked("a", :replaced, :none, true)
      assert asked() == %{"a" => 1, "d" => 1, {"d", :lookup} => 1}
      assert state(circuit) == :half_open
    end

    test "an empty answer is filled whatever fields the added log has", %{chain: chain, tip: tip} do
      fields = %{"blockTimestamp" => "0x66", "extra" => %{"a" => 1.5}}
      whole = [Map.merge(row(tip, log()), fields)]
      add_upstreams(chain, [{"a", []}, {"b", whole}])
      hold(chain, "a", tip)

      assert get_logs(chain, 1)["result"] == whole
      assert_looked("a", :replaced, :none, true)
    end

    test "a gap one block below the end of the search is found too", %{chain: chain} do
      below = header(@tip - 1, [log()])
      tip = header(@tip, [], parent: below)
      add_upstreams(chain, [{"a", []}, {"b", [row(below, log())]}])
      hold(chain, "a", below)
      hold(chain, "a", tip)

      assert get_logs(chain, 10)["result"] == [row(below, log())]
      assert_looked("a", :replaced, :none, true)
    end

    test "a search by the held block's hash is repaired, another hash is not asked about", %{
      chain: chain,
      tip: tip
    } do
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
      hold(chain, "a", tip)

      assert get_logs(chain, tip["hash"])["result"] == [row(tip, log())]
      assert_looked("a", :replaced, :none, true)
      assert asked() == %{"a" => 1, "b" => 1}

      assert get_logs(chain, @other)["result"] == []
      assert_looked("a", :unchecked, :no_header, false)
      assert asked() == %{"a" => 1}
    end

    # Without head polls, and with a first provider that answers, nothing has opened the others.
    test "the next provider is opened and asked, and none after it is opened", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      :ok = put_chain(chain, "light", %{background_observations: false})
      add_upstreams(chain, [{"a", []}, {"b", whole}, {"c", whole}])
      hold(chain, "a", tip)
      unopened(chain, %{"b" => 0, "c" => 0})

      assert get_logs(chain, 1)["result"] == whole
      assert_looked("a", :replaced, :none, true)
      assert asked() == %{"a" => 1, "b" => 1, {"b", :lookup} => 1}
    end

    # Channels belong to a profile, and head polls open a shared provider's in one of them only.
    test "a provider opened in another profile only is opened and asked", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      add_upstreams(chain, [{"a", []}, {"b", whole}])
      {:ok, providers} = ConfigStore.get_providers("public", chain)

      on_exit(fn ->
        Lasso.ProfileChainSupervisor.stop_profile_chain("shares", chain)
        ChainHelper.remove_chain("shares", chain)
      end)

      :ok = put_chain(chain, "light", %{}, "shares", providers)
      open(chain, ["a", "b"])
      assert TransportRegistry.list_provider_channels("shares", chain, "b") == []
      hold(chain, "a", tip)

      assert get_logs(chain, 1, "/rpc/profile/shares/priority/#{chain}")["result"] == whole
      assert_looked("a", :replaced, :none, true, 1_500, "shares")
      assert asked() == %{"a" => 1, "b" => 1}
    end

    test "a provider without budget for the question gives way to the next", %{
      chain: chain,
      tip: tip
    } do
      spent = %{request_budget: %{requests_per_second: 1, burst: 1}}
      add_upstreams(chain, [{"a", []}, {"b", [], spent}, {"c", [row(tip, log())]}])
      open(chain, ["c"])
      get_logs(chain, 1, "/rpc/provider/b/#{chain}")
      hold(chain, "a", tip)
      flush()

      assert get_logs(chain, 1)["result"] == [row(tip, log())]
      assert asked() == %{"a" => 1, "c" => 1}
    end
  end

  describe "served at once, with no second question" do
    test "a row at every height looked at", %{chain: chain} do
      below = header(@tip - 1, [log()])
      tip = header(@tip, [log()], parent: below)
      rows = [row(below, log()), row(tip, log())]
      add_upstreams(chain, [{"a", rows}, {"b", []}])
      for header <- [below, tip], do: hold(chain, "a", header)

      response = get_logs(chain, 100)
      assert response["result"] == rows
      assert response["lasso_meta"]["log_check"]["bloom_check"] == "not_needed"
      assert_looked("a", :not_needed, :none, false)
      assert asked() == %{"a" => 1}
    end

    test "no header held, named and counted for the chain", %{chain: chain, tip: tip} do
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])

      response = get_logs(chain, 1)
      assert response["result"] == []

      assert %{"bloom_check" => "unchecked", "bloom_reason" => "no_header"} =
               response["lasso_meta"]["log_check"]

      assert_looked("a", :unchecked, :no_header, false)
      assert asked() == %{"a" => 1}
    end

    test "a bloom that rules the filter out, credited to its header's provider", %{chain: chain} do
      tip = header(@tip, [log(topics: [@other])])
      add_upstreams(chain, [{"a", []}, {"b", []}])
      hold(chain, "b", tip)

      check = get_logs(chain, 1)["lasso_meta"]["log_check"]
      assert %{"bloom_check" => "agreed", "completeness" => "unverified"} = check

      assert check["bloom_blocks"] == [
               %{"number" => @tip, "hash" => tip["hash"], "header_provider" => "b"}
             ]

      assert_looked("a", :agreed, :none, false)
      assert asked() == %{"a" => 1}
    end

    test "a bloom too full to tell", %{chain: chain} do
      tip = Headers.build(@tip, bloom: <<-1::2048>>)
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
      hold(chain, "a", tip)

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :unchecked, :bloom_full, false)
      assert asked() == %{"a" => 1}
    end

    test "a pinned provider, or only another name of the same operator", %{
      chain: chain,
      tip: tip
    } do
      same = %{host: "a.localhost"}
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())], same}])
      hold(chain, "a", tip)

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :gap, :no_candidate, false)
      assert get_logs(chain, 1, "/rpc/provider/a/#{chain}")["result"] == []
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 2}
    end

    test "a provider the request excludes is never asked", %{chain: chain, tip: tip} do
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
      hold(chain, "a", tip)

      opts = %Lasso.RPC.RequestOptions{
        timeout_ms: 5_000,
        strategy: :priority,
        exclude_providers: ["b"]
      }

      assert {:ok, _response, _ctx} =
               Lasso.RPC.RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 [filter(1)],
                 opts
               )

      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1}
    end
  end

  describe "the first answer is served after the one question when" do
    test "the bloom matched by chance", %{chain: chain, tip: tip} do
      kept = assert_kept(chain, tip, [], :same_answer)

      # Nothing shows the answer passed over is wrong, so it isn't recorded as a failure.
      assert ["success", "success"] = for(%{"outcome" => o} <- kept["attempted_channels"], do: o)
    end

    test "the second provider fails, whose reply is then let go of", %{chain: chain, tip: tip} do
      test = self()

      observe([:lasso, :upstream_admission, :released], fn _measurements, metadata ->
        send(test, {:released, metadata.upstream_instance_id, metadata.reason})
      end)

      assert_kept(chain, tip, {:error, "header not found"}, :no_answer)
      instance = Providers.Catalog.lookup_instance_id("public", chain, "b")
      assert_receive {:released, ^instance, :log_alternate_discarded}
    end

    # The short wait is Lasso's own, so ending there is no failure of the provider's route.
    test "the second provider is slow, within the short wait", %{chain: chain, tip: tip} do
      slow = fn _filter ->
        Process.sleep(3_000)
        [row(tip, log())]
      end

      started = System.monotonic_time(:millisecond)
      assert_kept(chain, tip, slow, :no_answer)
      assert System.monotonic_time(:millisecond) - started < 1_500
      assert route_failures(chain, "b") == 0
    end

    # The question ends early enough to serve the first answer in the client's time, and running out
    # of that time is no failure of the provider's route either. A busy machine can use up the 50 ms
    # left for that, so one reply in time out of ten is enough: none would be if the question ran to
    # the end of the client's time.
    test "the client's own timeout ends the question first", %{chain: chain, tip: tip} do
      slow = fn _filter ->
        Process.sleep(3_000)
        [row(tip, log())]
      end

      assert_kept(chain, tip, slow, :no_answer, timeout_ms: 400)

      assert Enum.any?(1..10, fn _search ->
               started = now_us()
               response = get_logs(chain, 1, nil, [{"x-lasso-timeout-ms", "400"}])
               assert response["result"] == []
               now_us() - started < 400_000
             end)

      assert route_failures(chain, "b") == 0
    end

    # The first look counts towards the wait, so what it takes is gone from the question's.
    test "the first look took most of the short wait", %{chain: chain, tip: tip} do
      slow = fn _filter ->
        Process.sleep(3_000)
        []
      end

      slow_look(400)
      assert_kept(chain, tip, slow, :no_answer, wait_ms: 400)
    end

    # Reading the first answer outgrows the reader's heap. Read without that cap, it would only be
    # found to have rows the second answer lacks.
    test "the first answer is too large to read", %{chain: chain, tip: tip} do
      older = header(@tip - 50, [])
      first = for index <- 1..30_000, do: row(older, log(), index)
      assert_kept(chain, tip, [row(tip, log())], :unreadable_answer, first: first, width: 100)
    end

    test "the second provider is unavailable, which its route's record counts", %{
      chain: chain,
      tip: tip
    } do
      assert_kept(chain, tip, :unavailable, :no_answer)
      assert route_failures(chain, "b") == 1
    end

    test "the second provider is over its rate limit, and it is then left to rest", %{
      chain: chain,
      tip: tip
    } do
      refusal = {:error, "rate limit exceeded, try again in 30 seconds"}
      assert_kept(chain, tip, refusal, :no_answer)
      assert get_logs(chain, 1)["result"] == [row(tip, log())]
      assert asked() == %{"a" => 1, "c" => 1}
    end

    # Clients differ on which value of a repeated key they read, so the row has no one meaning.
    test "a row of the second answer spells a key twice", %{chain: chain, tip: tip} do
      twice =
        [row(tip, log())]
        |> Jason.encode!()
        |> String.replace(~s("removed":false), ~s("removed":true,"removed":false))

      assert_kept(chain, tip, fn _filter -> {:raw, twice} end, :unreadable_answer)
    end

    test "the second provider names another block at the height", %{chain: chain, tip: tip} do
      assert_kept(chain, tip, [%{row(tip, log()) | "blockHash" => @other}], :different_block)
    end

    test "the held bloom rules out the log the second provider adds", %{chain: chain, tip: tip} do
      invented = log(topics: [@topic, @other])
      assert_kept(chain, tip, [row(tip, invented)], :bloom_disagrees)
    end

    # Lasso refuses any answer with a log outside the filter, so this one is never compared.
    test "the second provider adds a log the filter does not match", %{chain: chain} do
      topicless = log(topics: [@topic], address: "0x" <> String.duplicate("bb", 20))
      tip = header(@tip, [log(), topicless])
      assert_kept(chain, tip, [row(tip, topicless)], :no_answer)
    end

    test "the second provider lacks a row of the first", %{chain: chain, tip: tip} do
      kept = row(header(@tip - 50, []), log())
      assert_kept(chain, tip, [row(tip, log())], :rows_missing, first: [kept], width: 100)
    end

    test "the second provider alters a row of the first", %{chain: chain, tip: tip} do
      kept = row(header(@tip - 50, []), log())
      second = [%{kept | "data" => "0xff"}, row(tip, log())]
      assert_kept(chain, tip, second, :rows_differ, first: [kept], width: 100)
    end

    # Whole objects are compared, so a field or a spelling only one provider uses counts.
    for {label, first, second} <- [
          {"another blockTimestamp", %{"blockTimestamp" => "0x65"},
           %{"blockTimestamp" => "0x66"}},
          {"another transactionHash", %{},
           %{"transactionHash" => "0x" <> String.duplicate("88", 32)}},
          {"no blockTimestamp", %{"blockTimestamp" => "0x65"}, %{}},
          {"a blockTimestamp the first leaves out", %{}, %{"blockTimestamp" => "0x65"}},
          {"an unknown field", %{}, %{"extra" => nil}},
          {"its address in another letter case", %{},
           %{"address" => "0x" <> String.duplicate("AA", 20)}}
        ] do
      test "the second provider gives a row of the first #{label}", %{chain: chain, tip: tip} do
        shared = row(header(@tip - 50, []), log())
        kept = Map.merge(shared, unquote(Macro.escape(first)))
        second = [Map.merge(shared, unquote(Macro.escape(second))), row(tip, log())]
        assert_kept(chain, tip, second, :rows_differ, first: [kept], width: 100)
      end
    end

    test "the second provider also adds a row where no header is held", %{chain: chain, tip: tip} do
      unsupported = row(header(@tip - 50, []), log())
      assert_kept(chain, tip, [unsupported, row(tip, log())], :no_header, width: 100)
    end

    test "the second provider also adds to a block the first had rows in", %{
      chain: chain,
      tip: tip
    } do
      partial = header(@tip - 50, [])
      first = [row(partial, log())]
      second = [row(partial, log()), row(partial, log(), 1), row(tip, log())]
      assert_kept(chain, tip, second, :partial_block, first: first, width: 100)
    end

    test "the second provider adds a row at another held block only", %{chain: chain} do
      older = header(@tip - 2, [log()])
      between = header(@tip - 1, [], parent: older)
      tip = header(@tip, [log()], parent: between)
      opts = [held: [older, between], width: 3]
      assert_kept(chain, tip, [row(older, log())], :not_at_gap, opts)
    end

    test "only the second provider's own header supports its logs", %{chain: chain, tip: tip} do
      add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
      hold(chain, "b", tip)

      # Asking it could settle nothing, so nobody is asked.
      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1}
    end
  end

  # The reply says how long its providers took. Each takes long enough to show if it is left out or
  # counted twice.
  describe "each provider's time is counted once when" do
    for {label, second, served} <- [
          {"the second provider fails", {:error, "header not found"}, :first},
          {"the second provider's error is final", {:error, "execution reverted"}, :first},
          {"the second answer is passed over", [], :first},
          {"the second answer is served", :whole, :second}
        ] do
      test label, %{chain: chain, tip: tip} do
        whole = [row(tip, log())]
        slow_pair(chain, tip, answer(unquote(Macro.escape(second)), whole))

        %{"result" => result, "lasso_meta" => meta} = get_logs(chain, 1)
        assert result == answer(unquote(served), whole)
        assert_in_delta meta["upstream_latency_ms"], 600, 99
      end
    end

    test "nobody else is asked", %{chain: chain, tip: tip} do
      slow_pair(chain, tip, [row(tip, log())])
      slow_look(600)

      %{"result" => [], "lasso_meta" => meta} = get_logs(chain, 1)
      assert_in_delta meta["upstream_latency_ms"], 400, 99
      assert asked() == %{"a" => 1}
    end

    test "the caller leaves while the second answer is compared", %{chain: chain, tip: tip} do
      test = self()

      # Admission may see the caller leave before the request does. Head polls end for other reasons.
      observe([:lasso, :upstream_admission, :released], fn _measurements, metadata ->
        if metadata.reason in [:caller_abandoned, :owner_down],
          do: send(test, {:released, metadata.upstream_instance_id})
      end)

      slow_pair(chain, tip, [row(tip, log())])
      scope = leaves_at_look(chain, 590_000)
      assert {:error, %{category: :cancelled}, ctx} = search_in(scope, chain)
      assert_in_delta ctx.upstream_latency_ms, 600, 99

      # Each answer is let go of once.
      for name <- ["a", "b"] do
        instance = instance(chain, name)
        assert_receive {:released, ^instance}
        refute_receive {:released, ^instance}, 50
      end
    end
  end

  test "a first look that takes the whole wait asks nobody and serves the first answer", %{
    chain: chain,
    tip: tip
  } do
    add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
    hold(chain, "a", tip)
    slow_look(600)

    response = get_logs(chain, 1)
    assert response["result"] == []
    assert response["lasso_meta"]["selected_provider"]["id"] == "a"
    assert_looked("a", :gap, :no_candidate, false)
    assert asked() == %{"a" => 1}
  end

  # "b" is ahead of "c", and opening it first would leave "c" none of the wait. No head poll runs,
  # since one could open "b" before the search.
  test "a provider that won't open takes none of the wait while another is open", %{
    chain: chain,
    tip: tip
  } do
    :ok = put_chain(chain, "light", %{background_observations: false})
    add_upstreams(chain, [{"a", []}, {"b", []}, {"c", [row(tip, log())]}])
    open(chain, ["c"])
    hold(chain, "a", tip)
    unopened(chain, %{"b" => 5_000})

    assert get_logs(chain, 1)["result"] == [row(tip, log())]
    assert_looked("a", :replaced, :none, true)
    assert asked() == %{"a" => 1, "c" => 1}
  end

  test "a provider that won't open gives way to the next", %{chain: chain, tip: tip} do
    :ok = put_chain(chain, "light", %{background_observations: false})
    add_upstreams(chain, [{"a", []}, {"b", []}, {"c", [row(tip, log())]}])
    hold(chain, "a", tip)
    unopened(chain, %{"b" => 100, "c" => 0})

    assert get_logs(chain, 1)["result"] == [row(tip, log())]
    assert_looked("a", :replaced, :none, true)
    assert asked() == %{"a" => 1, "c" => 1, {"b", :lookup} => 1, {"c", :lookup} => 1}
  end

  # Opening "b" could take 5 s of the request's own 30.
  test "with none that opens within the wait, the first answer is served then", %{
    chain: chain,
    tip: tip
  } do
    :ok = put_chain(chain, "light", %{background_observations: false})
    add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
    hold(chain, "a", tip)
    unopened(chain, %{"b" => 5_000})
    started = now_us()

    response = get_logs(chain, 1)
    assert now_us() - started < 1_500_000
    assert response["result"] == []
    assert response["lasso_meta"]["selected_provider"]["id"] == "a"
    assert_looked("a", :gap, :no_candidate, false)
    assert asked() == %{"a" => 1, {"b", :lookup} => 1}
  end

  test "a provider reached only over a WebSocket that isn't connected is not waited for", %{
    chain: chain,
    tip: tip
  } do
    previous = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, previous) end)

    # It takes connections and never answers the upgrade.
    {:ok, silent} = :gen_tcp.listen(0, active: false)
    {:ok, port} = :inet.port(silent)
    socket = %{id: "b", name: "b", priority: 2, ws_url: "ws://b.localhost:#{port}"}
    add_upstreams(chain, [{"a", []}])
    assert {:ok, "b"} = Providers.add_provider("public", chain, socket, validate: false)
    hold(chain, "a", tip)
    started = now_us()

    assert get_logs(chain, 1)["result"] == []
    assert now_us() - started < 400_000
    assert_looked("a", :gap, :no_candidate, false)
  end

  # The second question never goes to a provider the current configuration may not allow.
  describe "the providers are reloaded" do
    test "while the first one answers, and nobody else is asked", %{chain: chain, tip: tip} do
      reloads = fn _filter ->
        reload()
        []
      end

      add_upstreams(chain, [{"a", reloads}, {"b", [row(tip, log())]}])
      hold(chain, "a", tip)

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1}
    end

    test "while the second question is on its way, and it goes no further", %{
      chain: chain,
      tip: tip
    } do
      test = self()
      spent = %{request_budget: %{requests_per_second: 1, burst: 1}}
      add_upstreams(chain, [{"a", []}, {"b", [], spent}, {"c", [row(tip, log())]}])
      open(chain, ["c"])
      get_logs(chain, 1, "/rpc/provider/b/#{chain}")
      hold(chain, "a", tip)
      flush()

      # "b" is refused for its spent budget before the send, and "c" would be next.
      observe([:lasso, :upstream_admission, :rejected], fn _measurements, _metadata ->
        reload()
        send(test, :refused)
      end)

      assert get_logs(chain, 1)["result"] == []
      assert_received :refused
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1}
    end
  end

  test "a read not done within the wait is unreadable, and its process ends" do
    test = self()

    stuck = fn ->
      send(test, {:reading, self()})
      Process.sleep(:infinity)
    end

    reads = Task.async(fn -> LogEvidence.capped(%{stuck: stuck}, now_us() + 300_000) end)
    assert_receive {:reading, reader}
    ref = Process.monitor(reader)
    assert Task.await(reads) == %{stuck: :unreadable}
    assert_receive {:DOWN, ^ref, :process, ^reader, :killed}
  end

  # "a" is known to be behind and only "b" to have reached the block, so missing-block recovery may
  # ask "b" and nobody else. "c" has the logs too.
  describe "the first provider is behind the block" do
    for level <- ["light", "off"] do
      test "and recovery at #{level} asks the one that has it, however late it answers", %{
        chain: chain,
        tip: tip
      } do
        late = fn _filter ->
          Process.sleep(700)
          [row(tip, log())]
        end

        :ok = put_chain(chain, unquote(level))
        add_upstreams(chain, [{"a", []}, {"c", [row(tip, log())]}, {"b", late}], ["b"])
        behind(chain, tip)

        response = get_logs(chain, 1)
        assert response["result"] == [row(tip, log())]
        assert response["lasso_meta"]["selected_provider"]["id"] == "b"
        assert asked() == %{"a" => 1, "b" => 1}

        if unquote(level) == "light" do
          assert response["lasso_meta"]["log_check"]["bloom_check"] == "not_needed"
          assert_looked("a", :gap, :recovery, false)
          assert_looked("b", :not_needed, :none, false)
        end
      end

      for {label, config} <- [
            {"does not serve logs", %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}},
            {"is rate limited", %{}}
          ] do
        test "and the one that has it #{label}, at #{level}", %{chain: chain, tip: tip} do
          refusal = {:error, "rate limit exceeded, try again in 30 seconds"}
          config = unquote(Macro.escape(config))
          :ok = put_chain(chain, unquote(level))

          add_upstreams(chain, [{"a", []}, {"b", refusal, config}, {"c", [row(tip, log())]}], [
            "b"
          ])

          behind(chain, tip)
          # Its refusal, where it serves logs, leaves it to rest.
          get_logs(chain, 1, "/rpc/provider/b/#{chain}")
          flush()

          response = get_logs(chain, 1)

          if unquote(level) == "light" do
            assert response["result"] == [row(tip, log())]
            assert response["lasso_meta"]["selected_provider"]["id"] == "c"
            assert_looked("a", :replaced, :none, true)
            assert asked() == %{"a" => 1, "c" => 1}
          else
            assert response["result"] == []
            refute Map.has_key?(asked(), "c")
          end
        end
      end

      test "and the one recovery picks refuses a range that another would take, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        narrow = %{capabilities: %{limits: %{max_block_range: 10}}}
        :ok = put_chain(chain, unquote(level))
        add_upstreams(chain, [{"a", []}, {"b", whole, narrow}, {"c", whole}], ["b", "c"])
        behind(chain, tip, ["b", "c"])

        response = get_logs(chain, 100)

        if unquote(level) == "light" do
          assert response["result"] == whole
          assert_looked("a", :replaced, :none, true)
          assert asked() == %{"a" => 1, "c" => 1}
        else
          assert response["result"] == []
          assert asked() == %{"a" => 1}
        end

        # Recovery asks "b" for a range it takes.
        response = get_logs(chain, 1)
        assert response["result"] == whole
        assert response["lasso_meta"]["selected_provider"]["id"] == "b"
        if unquote(level) == "light", do: assert_looked("a", :gap, :recovery, false)
      end

      # "d" can't be recovery's. Ahead of "b", recovery itself waits for it to open. After "b", nothing
      # does.
      for {place, order, limit_ms} <- [
            {"after", ["a", "b", "d"], 400},
            {"before", ["a", "d", "b"], 700}
          ] do
        test "and one that won't open is #{place} the one recovery picks, at #{level}", %{
          chain: chain,
          tip: tip
        } do
          late = fn _filter ->
            Process.sleep(200)
            [row(tip, log())]
          end

          logs = %{"a" => [], "b" => late, "d" => []}
          :ok = put_chain(chain, unquote(level))
          add_upstreams(chain, for(name <- unquote(order), do: {name, logs[name]}), ["b"])
          behind(chain, tip)
          time_out(unquote(limit_ms))
          unopened(chain, %{"d" => 300})

          assert get_logs(chain, 1)["result"] == [row(tip, log())]
          assert %{"a" => 1, "b" => 1} = asked()
        end
      end

      # Whether recovery asks is settled without opening a channel, so each is looked up as at `off`.
      test "and the one recovery picks has no open channel, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        :ok = put_chain(chain, unquote(level))
        add_upstreams(chain, [{"a", []}, {"b", whole}, {"c", whole}], ["b"])
        behind(chain, tip)
        unopened(chain, %{"b" => 0})

        assert get_logs(chain, 1)["result"] == whole
        assert asked() == %{"a" => 1, "b" => 1, {"b", :lookup} => 1}
        if unquote(level) == "light", do: assert_looked("a", :gap, :recovery, false)
      end

      test "and the one recovery picks rests while no other has an open channel, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        :ok = put_chain(chain, unquote(level), %{background_observations: false})
        add_upstreams(chain, [{"a", []}, {"b", rests_once(whole)}, {"c", whole}], ["b"])
        behind(chain, tip)
        get_logs(chain, 1, "/rpc/provider/b/#{chain}")
        flush()
        unopened(chain, %{"c" => 0})

        assert get_logs(chain, 1)["result"] == whole
        served = if unquote(level) == "light", do: "c", else: "b"
        assert asked() == %{"a" => 1, served => 1, {"c", :lookup} => 1}
        if unquote(level) == "light", do: assert_looked("a", :replaced, :none, true)
      end
    end

    test "and recovery still runs when light's question is refused before it is sent", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      spent = %{request_budget: %{requests_per_second: 1, burst: 1}}
      add_upstreams(chain, [{"a", []}, {"b", rests_once(whole)}, {"c", whole, spent}], ["b"])
      behind(chain, tip)
      get_logs(chain, 1, "/rpc/provider/b/#{chain}")
      flush()
      get_logs(chain, 1, "/rpc/provider/c/#{chain}")
      flush()

      response = get_logs(chain, 1)
      assert response["result"] == whole
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1, "b" => 1}
    end

    # "c" takes its place in line and is refused by its own budget before the send.
    test "and a question refused before it is sent leaves nothing behind", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      spent = %{request_budget: %{requests_per_second: 1, burst: 1}}
      :ok = put_chain(chain, "light", %{background_observations: false})
      add_upstreams(chain, [{"a", []}, {"b", rests_once(whole)}, {"c", whole, spent}], ["b"])
      behind(chain, tip)
      for name <- ["b", "c"], do: get_logs(chain, 1, "/rpc/provider/#{name}/#{chain}")
      flush()

      test = self()
      leases = :counters.new(2, [])
      names = for name <- ["a", "b", "c"], do: instance(chain, name)

      for {event, index} <- [accepted: 1, released: 2] do
        observe([:lasso, :upstream_admission, event], fn _measurements, metadata ->
          if metadata.upstream_instance_id in names and
               metadata[:reason] != :upstream_request_budget,
             do: :counters.add(leases, index, 1)
        end)
      end

      observe([:lasso, :rpc, :runner_send_mismatch], fn _measurements, metadata ->
        send(test, {:mismatch, metadata})
      end)

      monitors = Process.info(test, :monitors)
      assert {:ok, response, ctx} = search_in(ExecutionScope.local(), chain)
      assert Response.Success.decode_result(response) == {:ok, whole}
      :ok = Response.Success.release_capacity(response, :served)
      assert Process.info(test, :monitors) == monitors
      assert_looked("a", :gap, :no_candidate, false)
      assert asked() == %{"a" => 1, "b" => 1}
      assert {:counters.get(leases, 1), :counters.get(leases, 2)} == {3, 3}
      # The refused attempt was reported, so it counts and none after it has its id.
      assert ctx.request.budget.candidate_admission_count == 3

      # By now "c" may be asked again, and a timer left from its refusal would have fired.
      Process.sleep(1_100)
      assert get_logs(chain, 1, "/rpc/provider/c/#{chain}")["result"] == whole
      flush()
      {:messages, left} = Process.info(test, :messages)
      assert Enum.reject(left, &match?({:ended, _}, &1)) == []
    end

    for {label, recovers?} <- [{"with recovery to follow", true}, {"with none", false}] do
      test "and nobody is asked for a caller who leaves before light's question, #{label}", %{
        chain: chain,
        tip: tip
      } do
        test = self()
        whole = [row(tip, log())]
        add_upstreams(chain, [{"a", []}, {"b", rests_once(whole)}, {"c", whole}], ["b"])
        if unquote(recovers?), do: behind(chain, tip), else: hold(chain, "a", tip)
        get_logs(chain, 1, "/rpc/provider/b/#{chain}")
        flush()

        observe([:lasso, :rpc, :null_recovery, :decision], fn _measurements, metadata ->
          send(test, {:recovery, metadata})
        end)

        scope = leaves_at_look(chain, 0)
        assert {:error, %{category: :cancelled}, _ctx} = search_in(scope, chain)
        assert_looked("a", :gap, :no_candidate, false)
        assert asked() == %{"a" => 1}
        refute_received {:recovery, _}
      end
    end

    for level <- ["off", "light"] do
      # A half-open circuit lets one trial through at a time, and "b" may be sent one request, so a
      # look that took either would leave recovery none.
      test "and the one recovery picks is on a half-open circuit, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        one = %{request_budget: %{requests_per_second: 1, burst: 1}}
        circuit = half_open(chain, unquote(level), tip, [{"b", whole, one}, {"c", whole}])

        response = get_logs(chain, 1)
        assert response["result"] == whole
        assert response["lasso_meta"]["selected_provider"]["id"] == "b"
        if unquote(level) == "light", do: assert_looked("a", :gap, :recovery, false)
        assert asked() == %{"a" => 1, "b" => 1}
        Eventually.assert_eventually(fn -> state(circuit) == :closed end)
      end

      # Neither a reconnect nor the heads that follow close the circuit: the first search does.
      test "and the one recovery picks is a WebSocket on a half-open circuit, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        circuit = half_open_socket(chain, unquote(level), tip, fn _filter -> whole end)

        for _ <- 1..2 do
          assert get_logs(chain, 1)["result"] == whole
          assert asked() == %{"a" => 1, "b over WebSocket" => 1}
          if unquote(level) == "light", do: assert_looked("a", :gap, :recovery, false)
          Eventually.assert_eventually(fn -> state(circuit) == :closed end)
          flush()
        end
      end

      for transport <- [:http, :ws] do
        test "and other searches don't wait on a half-open trial over #{transport}, at #{level}",
             %{
               chain: chain,
               tip: tip
             } do
          whole = [row(tip, log())]
          {logs, held} = held_back(whole)

          {circuit, asked} =
            if unquote(transport) == :http do
              upstreams = [{"b", logs}, {"c", whole}]
              {half_open(chain, unquote(level), tip, upstreams), "b"}
            else
              {half_open_socket(chain, unquote(level), tip, logs), "b over WebSocket"}
            end

          trial = Task.async(fn -> get_logs(chain, 1) end)
          assert_receive {:asked, ^asked}, 2_000
          flush()

          started = now_us()
          others = for _ <- 1..3, do: Task.async(fn -> get_logs(chain, 1)["result"] end)
          others = Task.await_many(others)
          assert now_us() - started < 1_000_000

          if unquote(level) == "light" do
            assert others == [whole, whole, whole]
            assert asked() == %{"a" => 3, "c" => 3}
            for _ <- 1..3, do: assert_looked("a", :replaced, :none, true)
          else
            assert others == [[], [], []]
            assert asked() == %{"a" => 3}
          end

          assert state(circuit) == :half_open
          Agent.update(held, fn _ -> :answers end)
          assert Task.await(trial)["result"] == whole
          Eventually.assert_eventually(fn -> state(circuit) == :closed end)
        end
      end

      # The trial has the request's own deadline, as at `off`.
      test "and a half-open trial that hangs takes the request's time, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        {logs, _held} = held_back(whole)
        half_open(chain, unquote(level), tip, [{"b", logs}, {"c", whole}])
        time_out(1_500)
        started = now_us()

        assert get_logs(chain, 1)["result"] == []
        assert (now_us() - started) in 1_300_000..2_000_000
        assert asked() == %{"a" => 1, "b" => 1}
      end

      test "and another request takes the half-open trial after the look, at #{level}", %{
        chain: chain,
        tip: tip
      } do
        whole = [row(tip, log())]
        {logs, held} = held_back(whole)
        circuit = half_open(chain, unquote(level), tip, [{"b", logs}, {"c", whole}])
        test = self()

        observe([:lasso, :rpc, :null_recovery, :decision], fn _measurements, metadata ->
          if metadata.result == :proposed do
            pinned = Task.async(fn -> get_logs(chain, 1, "/rpc/provider/b/#{chain}") end)
            Eventually.assert_eventually(fn -> trials(circuit) == 1 end)
            send(test, {:pinned, pinned.pid})
          end
        end)

        assert get_logs(chain, 1)["result"] == []
        assert_received {:pinned, _pid}
        assert asked() == %{"a" => 1, "b" => 1}
        if unquote(level) == "light", do: assert_looked("a", :gap, :recovery, false)
        Agent.update(held, fn _ -> :answers end)
      end

      for {label, rests?, cooldown_ms, state} <- [
            {"an open circuit", false, 60_000, :open},
            {"a half-open circuit and rate limited", true, 50, :half_open}
          ] do
        test "and the one recovery picks is on #{label}, at #{level}", %{chain: chain, tip: tip} do
          whole = [row(tip, log())]
          CircuitBreakerHelper.put_cooldown(unquote(cooldown_ms))
          :ok = put_chain(chain, unquote(level), %{background_observations: false})
          logs = if unquote(rests?), do: rests_once(whole), else: whole
          add_upstreams(chain, [{"a", []}, {"b", logs}, {"c", whole}])
          behind(chain, tip)
          if unquote(rests?), do: get_logs(chain, 1, "/rpc/provider/b/#{chain}")
          flush()
          circuit = {instance(chain, "b"), :http}
          CircuitBreaker.open(circuit)
          Eventually.assert_eventually(fn -> state(circuit) == unquote(state) end)

          if unquote(level) == "light" do
            assert get_logs(chain, 1)["result"] == whole
            assert_looked("a", :replaced, :none, true)
            assert asked() == %{"a" => 1, "c" => 1}
          else
            assert get_logs(chain, 1)["result"] == if(unquote(rests?), do: whole, else: [])
            refute Map.has_key?(asked(), "c")
          end
        end
      end
    end

    # Its breaker reads as half-open until its first audit, but refuses every request.
    test "and the one recovery picks has an open circuit whose breaker restarted", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]
      CircuitBreakerHelper.put_cooldown(60_000)
      :ok = put_chain(chain, "light", %{background_observations: false})
      add_upstreams(chain, [{"a", []}, {"b", whole}, {"c", whole}])
      behind(chain, tip)
      b = instance(chain, "b")
      CircuitBreaker.open({b, :http})
      Eventually.assert_eventually(fn -> state({b, :http}) == :open end)
      restart_suspended({b, :http})
      assert Providers.InstanceState.read_candidate_gate(b, :http) == {:half_open, false}

      assert get_logs(chain, 1)["result"] == whole
      assert_looked("a", :replaced, :none, true)
      assert asked() == %{"a" => 1, "c" => 1}
    end

    # "x" and "x2" are one upstream under two names. Recovery skips the second once the first failed.
    test "and one the request already tried comes before the one recovery picks", %{
      chain: chain,
      tip: tip
    } do
      whole = [row(tip, log())]

      add_upstreams(
        chain,
        [
          {"x", :unavailable},
          {"a", []},
          {"x2", nil, %{same_as: "x"}},
          {"b", whole},
          {"c", whole}
        ],
        ["x", "b"]
      )

      behind(chain, tip, ["x", "b"])

      response = get_logs(chain, 1)
      assert response["result"] == whole
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_looked("a", :gap, :recovery, false)
      assert asked() == %{"x" => 1, "a" => 1, "b" => 1}
    end

    test "and recovery does not start after light's question fails", %{chain: chain, tip: tip} do
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      whole = [row(tip, log())]

      add_upstreams(
        chain,
        [{"a", []}, {"b", whole, no_logs}, {"c", :unavailable}, {"d", whole}],
        ["b"]
      )

      behind(chain, tip)

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :gap, :no_answer, true)
      assert asked() == %{"a" => 1, "c" => 1}
    end
  end

  # "a" goes first and hangs, "b" leaves out the block's logs and "c" is asked about it. A hang
  # counts only when another provider's answer is accepted, and a held one that is served wasn't.
  describe "a provider that hangs on two reads, with `try_hung_providers_last`," do
    for {label, last, first?} <- [
          {"keeps its place when both served the held answer", :first, true},
          {"steps back when both served the second answer", :second, false}
        ] do
      test label, %{chain: chain, tip: tip} do
        whole = [row(tip, log())]
        last = answer(unquote(last), whole)
        hang = fn _filter -> Process.sleep(3_000) end

        time_out(2_000)
        add_upstreams(chain, [{"a", hang}, {"b", []}, {"c", last}])
        try_hung_last()
        open(chain, ["a", "b", "c"])
        hold(chain, "b", tip)

        for _ <- 1..2 do
          assert get_logs(chain, 1)["result"] == last
          assert asked() == %{"a" => 1, "b" => 1, "c" => 1}
        end

        get_logs(chain, 1)
        assert Map.has_key?(asked(), "a") == unquote(first?)
      end
    end
  end

  # The chain's block at the height has none of the wanted logs, and the first provider says so.
  describe "a replaced block that had logs" do
    test "is not asked about once its replacement is held too", %{
      chain: chain,
      tip: replaced
    } do
      tip = header(@tip, [], extra: 1)
      next = header(@tip + 1, [], parent: tip)
      add_upstreams(chain, [{"a", []}, {"b", [row(replaced, log())]}])
      for header <- [replaced, tip, next], do: hold(chain, "a", header)

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :unchecked, :contested, false)
      assert asked() == %{"a" => 1}
    end

    test "is not asked about while providers name two blocks at the height", %{
      chain: chain,
      tip: replaced
    } do
      add_upstreams(chain, [{"a", []}, {"b", [row(replaced, log())]}])
      hold(chain, "a", replaced)
      hold(chain, "b", header(@tip, [], extra: 1))

      assert get_logs(chain, 1)["result"] == []
      assert_looked("a", :unchecked, :contested, false)
      assert asked() == %{"a" => 1}
    end

    test "is not served when it leaves the chain while the second provider answers", %{
      chain: chain,
      tip: replaced
    } do
      # As feeds do, it goes on to the next block without sending the one that took the height.
      next = header(@tip + 1, [], parent: header(@tip, [], extra: 1))

      reorganized = fn _filter ->
        hold(chain, "a", next)
        [row(replaced, log())]
      end

      assert_kept(chain, replaced, reorganized, :contested)
    end

    # The worst case: nothing Lasso holds says the block was replaced. The reply is unverified and
    # names the block's hash, which a client can compare with a node it trusts.
    test "is served, named and unverified, while every held header and the second provider are on it",
         %{chain: chain, tip: replaced} do
      add_upstreams(chain, [{"a", []}, {"b", [row(replaced, log())]}])
      hold(chain, "a", replaced)

      response = get_logs(chain, 1)
      assert response["result"] == [row(replaced, log())]

      assert %{
               "completeness" => "unverified",
               "bloom_check" => "replaced",
               "bloom_blocks" => [%{"hash" => hash}]
             } = response["lasso_meta"]["log_check"]

      assert hash == replaced["hash"]
    end
  end

  # Not a guarantee: a bloom shows neither that a log exists nor its data. `full` reads receipts.
  test "KNOWN MISS: an invented log the held bloom leaves room for is served", %{
    chain: chain,
    tip: tip
  } do
    invented = row(tip, log(data: "0x" <> String.duplicate("99", 32)))
    add_upstreams(chain, [{"a", []}, {"b", [invented]}])
    hold(chain, "a", tip)

    response = get_logs(chain, 1)
    assert response["result"] == [invented]
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
  end

  for {name, hash} <- [{"wrong", "0x" <> String.duplicate("99", 32)}, {"missing", nil}] do
    @hash hash
    test "KNOWN MISS: an added log whose transaction hash is #{name} is served", %{
      chain: chain,
      tip: tip
    } do
      added = %{row(tip, log()) | "transactionHash" => @hash}
      add_upstreams(chain, [{"a", []}, {"b", [added]}])
      hold(chain, "a", tip)

      response = get_logs(chain, 1)
      assert response["result"] == [added]
      assert response["lasso_meta"]["log_check"]["bloom_check"] == "replaced"
      assert response["lasso_meta"]["log_check"]["log_contents"] == "unverified"
    end
  end

  test "with the level off nothing is looked at and the reply is as before", %{
    chain: chain,
    tip: tip
  } do
    :ok = put_chain(chain, "off")
    add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
    hold(chain, "a", tip)

    response = get_logs(chain, 1)
    assert response["result"] == []

    assert response["lasso_meta"]["log_check"] |> Map.keys() |> Enum.sort() ==
             ["canonicality", "completeness", "filter_match", "log_contents"]

    assert asked() == %{"a" => 1}
    refute_received {:looked, _, _}
  end

  test "at `after`, no header is looked at and no other provider is asked for the logs", %{
    chain: chain,
    tip: tip
  } do
    :ok = put_chain(chain, "after")
    add_upstreams(chain, [{"a", []}, {"b", [row(tip, log())]}])
    hold(chain, "a", tip)

    response = get_logs(chain, 1)
    assert response["result"] == []
    assert %{"verify_logs" => "after"} = check = response["lasso_meta"]["log_check"]
    refute Map.has_key?(check, "bloom_check")

    assert %{"a" => 1} = asked = asked()
    refute Map.has_key?(asked, "b")
    refute_received {:looked, _, _}
  end

  # One gap at `tip`, and a second answer that must not be served in place of the first. A third
  # provider has the logs and is never asked.
  defp assert_kept(chain, tip, second, reason, opts \\ []) do
    first = Keyword.get(opts, :first, [])
    width = Keyword.get(opts, :width, 1)
    add_upstreams(chain, [{"a", first}, {"b", second}, {"c", first ++ [row(tip, log())]}])
    for header <- Keyword.get(opts, :held, []) ++ [tip], do: hold(chain, "a", header)

    timeout_ms = opts[:timeout_ms]
    headers = if timeout_ms, do: [{"x-lasso-timeout-ms", "#{timeout_ms}"}], else: []
    started = System.monotonic_time(:millisecond)
    response = get_logs(chain, width, nil, headers)
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert response["result"] == first
    assert response["lasso_meta"]["selected_provider"]["id"] == "a"

    assert %{"completeness" => "unverified", "bloom_check" => "gap", "bloom_reason" => named} =
             response["lasso_meta"]["log_check"]

    assert named == Atom.to_string(reason)
    assert_looked("a", :gap, reason, true, Keyword.get(opts, :wait_ms, 1_500))
    assert asked() == %{"a" => 1, "b" => 1}

    # The request is recorded as answered by the provider whose answer was served.
    assert_receive {:ended, %{provider_id: "a", result: :success, diagnostic: :request_returned}}
    response["lasso_meta"]
  end

  defp answer(:whole, whole), do: whole
  defp answer(:second, whole), do: whole
  defp answer(:first, _whole), do: []
  defp answer(second, _whole), do: second

  # "a" takes 400 ms to leave out the tip's logs, and "b" 200 ms to answer.
  defp slow_pair(chain, tip, second) do
    slow = fn ms, reply ->
      fn _filter ->
        Process.sleep(ms)
        reply
      end
    end

    add_upstreams(chain, [{"a", slow.(400, [])}, {"b", slow.(200, second)}])
    hold(chain, "a", tip)
  end

  defp instance(chain, name), do: Providers.Catalog.lookup_instance_id("public", chain, name)

  defp search_in(scope, chain) do
    opts = %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 30_000}
    RequestPipeline.execute_owned(scope, chain, "eth_getLogs", [filter(1)], opts)
  end

  # The scope of a caller who leaves at the first reading of held headers after this long.
  defp leaves_at_look(chain, after_us) do
    caller = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(caller, :kill) end)
    :ok = :meck.new(HeldHeaders, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(HeldHeaders) end)
    started = now_us()

    :meck.expect(HeldHeaders, :at, fn chain_id, number ->
      if chain_id == chain and now_us() - started >= after_us do
        monitor = Process.monitor(caller)
        Process.exit(caller, :kill)
        receive do: ({:DOWN, ^monitor, :process, ^caller, _reason} -> :ok)
      end

      :meck.passthrough([chain_id, number])
    end)

    ExecutionScope.monitored(self(), caller)
  end

  defp assert_looked(provider, result, reason, asked?, wait_ms \\ 1_500, profile \\ "public") do
    assert_receive {:looked, %{count: 1, wait_us: wait_us}, metadata}, 2_000

    assert %{provider_id: ^provider, result: ^result, reason: ^reason, asked: ^asked?} = metadata
    assert metadata.profile == profile
    assert wait_us > 0 == asked?
    assert wait_us < wait_ms * 1_000
  end

  defp asked do
    Process.sleep(100)
    drain(%{})
  end

  defp flush do
    asked()

    receive do
      {:looked, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp drain(acc) do
    receive do
      {:asked, name} -> drain(Map.update(acc, name, 1, &(&1 + 1)))
      {:asked, name, method} -> drain(Map.update(acc, {name, method}, 1, &(&1 + 1)))
    after
      0 -> acc
    end
  end

  defp observe(event, fun) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _, sizes, metadata, _ -> fun.(sizes, metadata) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp reload do
    before = Providers.Catalog.publication()
    :ok = Providers.Catalog.build_from_config()
    true = Providers.Catalog.publication() != before
  end

  # Makes each lookup of held headers take this long.
  defp slow_look(ms) do
    :ok = :meck.new(HeldHeaders, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(HeldHeaders) end)

    :meck.expect(HeldHeaders, :at, fn chain_id, number ->
      Process.sleep(ms)
      :meck.passthrough([chain_id, number])
    end)
  end

  # Closes these providers' channels and reports each lookup of them for a search. One given a time then takes
  # that long, within the caller's deadline, and doesn't open.
  defp unopened(chain, providers) do
    test = self()

    for {name, _ms} <- providers,
        do: :ok = TransportRegistry.close_channel_sync("public", chain, name, :http)

    :ok = :meck.new(TransportRegistry, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(TransportRegistry) end)

    :meck.expect(TransportRegistry, :get_channel_from_plan, fn plan,
                                                               %{id: id} = candidate,
                                                               transport,
                                                               method,
                                                               opts ->
      ms = providers[id]
      if ms && method == "eth_getLogs", do: send(test, {:asked, id, :lookup})

      if ms in [nil, 0] do
        :meck.passthrough([plan, candidate, transport, method, opts])
      else
        left_ms = if opts[:deadline_us], do: div(opts[:deadline_us] - now_us(), 1_000), else: ms
        left_ms |> max(0) |> min(ms) |> Process.sleep()
        {:error, :registry_timeout}
      end
    end)
  end

  # Refuses the first search, which leaves the provider to rest, and answers those after it.
  defp rests_once(logs) do
    refused = :atomics.new(1, [])

    fn _filter ->
      if :atomics.add_get(refused, 1, 1) == 1,
        do: {:error, "rate limit exceeded, try again in 30 seconds"},
        else: logs
    end
  end

  defp time_out(ms) do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, "eth_getLogs", ms))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
  end

  defp try_hung_last do
    document = Enum.find(ConfigStore.published_fleet().documents, &(&1.profile_id == "public"))
    :ok = ConfigStore.update_profile(Map.put(document, :try_hung_providers_last, true))
    on_exit(fn -> :ok = ConfigStore.update_profile(document) end)
  end

  defp now_us, do: System.monotonic_time(:microsecond)

  defp put_chain(chain, level, monitoring \\ %{}, profile \\ "public", providers \\ []) do
    ChainHelper.put_chain(profile, chain, %{
      display_name: "Log gap",
      providers: providers,
      monitoring: monitoring,
      verify_logs: level
    })
  end

  # Each upstream is its own operator, on a host of its own name, unless its config names a host.
  # A provider's channel opens at its first head poll, or its first request.
  # With `reached`, head polls find only those at the block, so none undoes what `behind` says.
  # One that is the `same_as` another shares its URL, and so its instance.
  defp add_upstreams(chain, upstreams, reached \\ nil) do
    for {upstream, priority} <- Enum.with_index(upstreams, 1) do
      {name, logs, config} =
        case upstream do
          {name, logs} -> {name, logs, %{}}
          upstream -> upstream
        end

      {same_as, config} = Map.pop(config, :same_as)
      {host, config} = Map.pop(config, :host, "#{same_as || name}.localhost")
      logs = if is_function(logs), do: logs, else: from_binary(:erlang.term_to_binary(logs))
      ref = {__MODULE__, chain, same_as || name}
      head = if reached, do: if(name in reached, do: @tip, else: @tip - 1), else: @tip + 1
      opts = [chain: chain, name: name, logs: logs, head: head, observer: self()]

      if is_nil(same_as) do
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
      end

      provider =
        Map.merge(config, %{
          id: name,
          name: name,
          priority: priority,
          url: "http://#{host}:#{:ranch.get_port(ref)}"
        })

      assert {:ok, ^name} = Providers.add_provider("public", chain, provider, validate: false)
    end
  end

  defp open(chain, names),
    do: for(id <- names, do: {:ok, _} = TransportRegistry.get_channel("public", chain, id, :http))

  # A listener keeps its options in each of its 100 acceptors, which share a binary but copy a list.
  defp from_binary(logs), do: fn _filter -> :erlang.binary_to_term(logs) end

  defp route_failures(chain, provider) do
    scope = AttemptProjection.scope_state("public", chain)
    instance = Providers.Catalog.lookup_instance_id("public", chain, provider)
    route = AttemptProjection.route_state(scope, instance, :http, "client_logs")
    if route, do: route.total_failures, else: 0
  end

  # Only "b" has reached the block, and sent its header. The channels are open, since `light` can't
  # judge recovery's pick over a closed one.
  defp behind(chain, tip, reached \\ ["b"]) do
    hold(chain, "b", tip)
    {:ok, providers} = ConfigStore.get_providers("public", chain)
    open(chain, Enum.map(providers, & &1.id))

    for {provider, height} <- [{"a", @tip - 1} | Enum.map(reached, &{&1, @tip})] do
      instance = Providers.Catalog.lookup_instance_id("public", chain, provider)
      :ok = BlockSyncRegistry.put_height(chain, instance, height, :http)
    end

    # In the same millisecond "a" would be known not to have the block, and be asked last.
    Process.sleep(2)
  end

  # Recovery's only pick is "b", on a half-open circuit.
  defp half_open(chain, level, tip, upstreams) do
    CircuitBreakerHelper.put_cooldown(50)
    :ok = put_chain(chain, level, %{background_observations: false})
    add_upstreams(chain, [{"a", []} | upstreams])
    behind(chain, tip)
    circuit = {instance(chain, "b"), :http}
    CircuitBreaker.open(circuit)
    Eventually.assert_eventually(fn -> state(circuit) == :half_open end)
    circuit
  end

  # The same over a WebSocket, which has reconnected and sent the block's header since its circuit
  # opened. "b" hasn't reached the block over HTTP.
  defp half_open_socket(chain, level, tip, logs) do
    previous = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, previous) end)
    CircuitBreakerHelper.put_cooldown(50)

    ref = {__MODULE__, :socket, chain}
    state = %{chain: chain, name: "b over WebSocket", logs: logs, observer: self()}
    dispatch = :cowboy_router.compile([{:_, [{"/", Socket, state}]}])
    {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)

    :ok = put_chain(chain, level, %{http_heads_interval_ms: 60_000})
    socket = %{ws_url: "ws://b.localhost:#{:ranch.get_port(ref)}", subscribe_new_heads: true}
    add_upstreams(chain, [{"a", []}, {"b", [], socket}, {"c", logs_of(tip)}], [])
    b = instance(chain, "b")

    assert_receive {:subscribed, first}, 10_000
    circuit = CircuitBreaker.owner({b, :ws})
    CircuitBreaker.open(circuit)
    Eventually.assert_eventually(fn -> state(circuit) == :half_open end)
    send(first, :drop)
    assert_receive {:subscribed, second}, 20_000
    assert second != first

    open(chain, ["a", "b", "c"])
    a = instance(chain, "a")
    :ok = BlockSyncRegistry.put_height(chain, a, @tip - 1, :http)
    Process.sleep(2)
    hold(chain, "b", tip)
    send(second, {:head, tip})

    Eventually.assert_eventually(fn ->
      match?({:ok, %{height: @tip}}, BlockSyncRegistry.get_observation(chain, b, :ws))
    end)

    {:ok, _} = TransportRegistry.get_channel("public", chain, "b", :ws)
    Process.sleep(100)
    assert state(circuit) == :half_open
    flush()
    circuit
  end

  # Suspended, the new breaker can't get to its first audit.
  defp restart_suspended(circuit) do
    name = CircuitBreaker.via_name(circuit)
    old = GenServer.whereis(name)
    monitor = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^old, :killed}, 1_000

    Eventually.assert_eventually(fn ->
      new = CircuitBreaker.safe_whereis(name)
      is_pid(new) and new != old
    end)

    new = CircuitBreaker.safe_whereis(name)
    :ok = :sys.suspend(new)
    on_exit(fn -> if Process.alive?(new), do: :sys.resume(new) end)

    assert {:ok, %{state: :open, control_health: :degraded, owner_pid: ^new}} =
             CircuitBreaker.Snapshot.lookup(circuit)
  end

  defp logs_of(tip), do: [row(tip, log())]
  defp state(circuit), do: CircuitBreaker.get_state(circuit).state

  defp trials(circuit) do
    {:ok, %{half_open_inflight: trials}} = CircuitBreaker.Snapshot.lookup(circuit)
    trials
  end

  # Logs that come only once the agent is told to answer.
  defp held_back(logs) do
    held = start_supervised!({Agent, fn -> :waits end})

    waits = fn _filter ->
      Eventually.assert_eventually(
        fn -> not Process.alive?(held) or Agent.get(held, & &1) == :answers end,
        timeout: 10_000
      )

      logs
    end

    {waits, held}
  end

  defp hold(chain, provider, header) do
    instance = Providers.Catalog.lookup_instance_id("public", chain, provider)
    HeldHeaders.put(chain, instance, header)
  end

  # A header whose bloom holds these logs. `extra` tells two blocks with one bloom apart.
  defp header(number, logs, opts \\ []) do
    values = for log <- logs, value <- [log["address"] | log["topics"]], do: value
    extra = Keyword.get(opts, :extra, 0)
    parent = if parent = opts[:parent], do: bytes(parent["hash"]), else: <<extra::256>>
    bloom = bloom([<<number::256>> | Enum.map(values, &bytes/1)])
    Headers.build(number, parent: parent, bloom: bloom)
  end

  defp bloom(values) do
    bits =
      for value <- values,
          <<_::5, bit::11 <- binary_part(ExKeccak.hash_256(value), 0, 6)>>,
          reduce: 0,
          do: (acc -> acc ||| 1 <<< bit)

    <<bits::2048>>
  end

  defp log(opts \\ []) do
    %{
      "address" => Keyword.get(opts, :address, @address),
      "topics" => Keyword.get(opts, :topics, [@topic]),
      "data" => Keyword.get(opts, :data, "0x")
    }
  end

  defp row(header, log, index \\ 0) do
    Map.merge(log, %{
      "blockNumber" => String.downcase(header["number"]),
      "blockHash" => header["hash"],
      "transactionHash" => "0x" <> String.duplicate("77", 32),
      "transactionIndex" => "0x0",
      "logIndex" => "0x" <> Integer.to_string(index, 16),
      "removed" => false
    })
  end

  defp hex(number), do: "0x" <> String.downcase(Integer.to_string(number, 16))
  defp bytes("0x" <> hex), do: Base.decode16!(hex, case: :mixed)

  # A search of the newest `width` blocks, or of the block a hash names.
  defp filter(width) when is_integer(width) do
    from = hex(@tip - width + 1)
    %{"address" => @address, "topics" => [@topic], "fromBlock" => from, "toBlock" => hex(@tip)}
  end

  defp filter(hash), do: %{"address" => @address, "topics" => [@topic], "blockHash" => hash}

  defp get_logs(chain, search, path \\ nil, headers \\ []) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    path = path || "/rpc/priority/#{chain}"
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter(search)]}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}#{path}?include_meta=body",
        [{"content-type", "application/json"} | headers],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
