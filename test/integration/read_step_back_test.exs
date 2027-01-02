defmodule Lasso.ReadStepBackTest do
  use ExUnit.Case, async: false

  alias Lasso.Operator.Commands
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Test.Harness.Fleet

  @moduletag :integration

  setup do
    directory = Application.fetch_env!(:lasso, :backend_config)[:config][:profiles_dir]
    path = Path.join(directory, "public.yml")
    contents = File.read!(path)

    clients =
      for key <- [:http_client, :ws_client_module],
          do: {key, Application.fetch_env!(:lasso, key)}

    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      File.write!(path, contents)
      Application.put_all_env(lasso: clients)
      assert :ok = Commands.reload()
    end)

    {:ok, path: path}
  end

  @hang {[], {:hold, :hang}}
  @answer {[], {:answer, "0x10"}}

  test "a route that hangs twice on a method follows the others for that method only", ctx do
    publish(ctx, [
      %{"eth_getBalance" => @hang, "eth_getTransactionCount" => @answer},
      %{"eth_getBalance" => @answer, "eth_getTransactionCount" => @answer}
    ])

    assert %{"result" => "0x10"} = read()
    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 2]

    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 3]

    assert %{"result" => "0x10"} = read("eth_getTransactionCount")
    assert asked("eth_getTransactionCount") == [1, 0]
  end

  test "a URL that names no strategy steps back too where the profile sets priority", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    configure(ctx, routes(), %{strategy: "priority"})

    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read("eth_getBalance", "", nil))
    assert asked() == [2, 2]

    for _ <- 1..4, do: assert(%{"result" => "0x10"} = read("eth_getBalance", "", nil))
    assert asked() == [2, 6]
  end

  test "a route that answers between two hangs keeps its place", ctx do
    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:answer, "0x10"}], {:hold, :hang}}},
      %{"eth_getBalance" => @answer}
    ])

    for _ <- 1..4, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [4, 3]
  end

  test "a request of Lasso's own that is answered clears no hang", ctx do
    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:answer, "0x10"}], {:hold, :hang}}},
      %{"eth_getBalance" => @answer}
    ])

    assert %{"result" => "0x10"} = read()
    assert {:ok, _, _} = system_read(provider_override: "p1")
    assert asked() == [2, 1]

    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [3, 3]
  end

  test "requests of Lasso's own that hang move no route back", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..2, do: assert({:ok, _, _} = system_read())
    assert asked() == [2, 2]

    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 3]
  end

  test "a read too heavy for every route moves no route back", ctx do
    too_heavy = {:error, -32_000, "execution timeout"}

    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}},
      %{"eth_getBalance" => {[too_heavy, too_heavy], {:answer, "0x10"}}}
    ])

    for _ <- 1..2, do: assert(%{"error" => _} = read())
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 2]
  end

  test "a provider that is removed and added again starts without its step back", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]

    [hung, healthy] = Process.get(:fleets)
    configure(ctx, [{healthy, 2, %{}}])
    Process.sleep(1_000)
    Fleet.script(hung, "eth_getBalance", [], {:answer, "0x10"})
    configure(ctx, [{hung, 1, %{}}, {healthy, 2, %{}}])

    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 3]
  end

  test "a slow answer that arrives while Lasso still waits is not a hang", ctx do
    publish(ctx, [%{"eth_getBalance" => @answer}, %{"eth_getBalance" => @answer}])
    pace(1, 1_000)

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [3, 0]
  end

  # The first try ends at 1,200 ms, so Lasso never uses these answers.
  test "over HTTP, answers that always come after the try has ended count as hangs", ctx do
    publish(ctx, [%{"eth_getBalance" => @answer}, %{"eth_getBalance" => @answer}])
    pace(1, 1_500)

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]
  end

  test "over WebSocket, answers that always come after the try has ended count as hangs", ctx do
    publish(ctx, [%{"eth_getBalance" => @answer}, %{"eth_getBalance" => @answer}])
    connect(ctx)
    pace(1, 1_500)

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read("eth_getBalance", "?transport=ws"))

    # The fake takes one WebSocket request at a time, so p1 gets the second read only after the
    # probe the first hang asked for, and would get a third one later still.
    for _ <- 1..2 do
      assert_receive {:fleet, _, %{fleet: "p1", request: %{"method" => "eth_getBalance"}}}, 5_000
    end

    refute_receive {:fleet, _, %{fleet: "p1", request: %{"method" => "eth_getBalance"}}}, 2_000
    assert asked() == [2, 3]
  end

  test "an answer outweighs the hangs of reads that began before it", ctx do
    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}},
      %{"eth_getBalance" => @answer}
    ])

    older = for _ <- 1..2, do: Task.async(fn -> read() end)
    for _ <- 1..2, do: assert_receive({:fleet, _pid, %{action: {:hold, :hang}}}, 1_000)
    Process.sleep(300)
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 0]

    assert [%{"result" => "0x10"}, %{"result" => "0x10"}] = Task.await_many(older)
    assert %{"result" => "0x10"} = read()
    assert asked() == [4, 2]
  end

  test "a route that hangs steps back even where the method's routes list it first", ctx do
    fleets = publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    # The priorities say the opposite, so only the method's routes put the hung one first.
    routes = for {fleet, n} <- Enum.with_index(fleets, 1), do: {fleet, 3 - n, %{}}
    configure(ctx, routes, %{routes: %{"eth_getBalance" => %{"prefer" => ["p1", "p2"]}}})

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]
  end

  test "a hang is judged by the timeout the profile sets for the method", ctx do
    fleets = publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    # The first try gets 900 ms of these, less than half the default 2,000 ms.
    routes = for {fleet, n} <- Enum.with_index(fleets, 1), do: {fleet, n, %{}}
    configure(ctx, routes, %{timeouts: %{"eth_getBalance" => 1_500}})

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]
  end

  test "a timeout under a client's own shorter timeout is not a hang", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    shortened = fn -> read("eth_getBalance", "?timeout_ms=1900") end

    for _ <- 1..3 do
      # Only a failed try reports how long it took, so `asked` counts p2's answers.
      assert [{"p1", waited}] = sends(1, fn -> assert %{"result" => "0x10"} = shortened.() end)
      # Half the method's own timeout, so without the client's this would count.
      assert waited >= 1_000
    end

    assert asked() == [3, 3]

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [5, 6]
  end

  test "a slow second route cut short after a hung first one keeps its place", ctx do
    publish(ctx, List.duplicate(%{"eth_getBalance" => @answer}, 3))
    script(1, "eth_getBalance", [], {:hold, :hang})
    pace(2, 600)

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert [2, 3, _] = asked()
  end

  test "an error answer between two hangs shows the route isn't hung", ctx do
    refused = {:error, -32_000, "upstream could not serve this request"}

    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, refused, {:hold, :hang}], {:answer, "0x10"}}},
      %{"eth_getBalance" => @answer}
    ])

    for _ <- 1..4, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [4, 3]
  end

  test "reads whose client left are no evidence of a hang", ctx do
    publish(ctx, [
      %{"eth_getBalance" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}},
      %{"eth_getBalance" => @answer}
    ])

    for _ <- 1..2, do: leave()
    Process.sleep(1_500)
    assert asked() == [2, 0]

    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 0]
  end

  test "after ten seconds one read tries the route, and what it finds decides", ctx do
    publish(ctx, [
      %{
        "eth_getBalance" => @hang,
        "eth_getTransactionCount" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}
      },
      %{"eth_getBalance" => @answer, "eth_getTransactionCount" => @answer}
    ])

    for method <- ["eth_getTransactionCount", "eth_getBalance"], _ <- 1..3, do: read(method)
    assert asked() == [2, 3]
    assert asked("eth_getTransactionCount") == [2, 3]

    Process.sleep(10_100)

    tasks = for _ <- 1..8, do: Task.async(fn -> read() end)
    assert Enum.all?(Task.await_many(tasks), &match?(%{"result" => "0x10"}, &1))
    assert asked() == [3, 11]
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 12]

    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read("eth_getTransactionCount"))
    assert asked("eth_getTransactionCount") == [4, 3]
  end

  test "a route that stepped back still serves when the others can't", ctx do
    answers_later = {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x20"}}
    methods = ["eth_getBalance", "eth_getTransactionCount", "eth_getCode"]

    publish(ctx, [Map.new(methods, &{&1, answers_later}), Map.new(methods, &{&1, @answer})])
    for method <- methods, _ <- 1..2, do: assert(%{"result" => "0x10"} = read(method))

    failing = {:status, 503, [], "{}"}
    script(2, "eth_getBalance", [], failing)
    assert %{"result" => "0x20"} = read()
    assert asked() == [3, 3]

    script(2, "eth_chainId", [], {:status, 429, [{"retry-after", "30"}], "{}"})
    assert %{"error" => _} = read("eth_chainId", "?provider_override=p2")
    assert %{"result" => "0x20"} = read("eth_getTransactionCount")
    assert asked("eth_getTransactionCount") == [3, 2]

    for _ <- 1..10, do: read("eth_getBalance", "?provider_override=p2")
    assert %{"result" => "0x20"} = read("eth_getCode")
    assert asked("eth_getCode") == [3, 2]
  end

  test "a route with no other to answer never steps back", ctx do
    publish(ctx, [%{"eth_getBalance" => {[{:hold, :hang}, {:hold, :hang}], {:answer, "0x10"}}}])

    for _ <- 1..2, do: assert(%{"error" => _} = read())
    assert %{"result" => "0x10"} = read()
    assert asked() == [3]
  end

  test "pinned and load balanced reads don't follow a step back", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]

    script(1, "eth_getBalance", [], {:answer, "0x20"})
    # Each of these picks its route at random, so read until the stepped back one answers.
    balanced = fn _ -> read("eth_getBalance", "", "load-balanced")["result"] end
    assert Enum.any?(1..50, &(balanced.(&1) == "0x20"))

    assert %{"result" => "0x10"} = read()
    assert %{"result" => "0x20"} = read("eth_getBalance", "?provider_override=p1")
  end

  test "profiles on one endpoint share its step back, and its other chains keep theirs", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())

    other = Path.join(Path.dirname(ctx.path), "step-back-other.yml")
    on_exit(fn -> File.rm!(other) end)
    [first, second] = Process.get(:fleets)
    routes = [{first, 1, %{}}, {second, 2, %{}}]
    write(other, "step-back-other", %{31_337 => routes, 31_338 => routes})

    assert %{"result" => "0x10"} = read("eth_getBalance", "", "priority", "step-back-other/31337")
    assert asked() == [2, 3]
    assert %{"result" => "0x10"} = read("eth_getBalance", "", "priority", "step-back-other/31338")
    assert asked() == [3, 4]
  end

  test "a slow answer gets the whole deadline when only a stepped-back route is left", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())

    # A try that kept time back would stop at 1,200 ms.
    pace(2, 1_500)
    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 3]
  end

  test "two stepped-back routes keep no time from the route ahead, and the first gets all it leaves",
       ctx do
    step_two_back(ctx)
    script(3, "eth_getBalance", [{:after, 1_500, {:answer, "0x30"}}], {:status, 503, [], "{}"})
    assert %{"result" => "0x30"} = read()
    assert asked() == [2, 4, 3]

    script(1, "eth_getBalance", [], {:after, 1_500, {:answer, "0x20"}})
    assert %{"result" => "0x20"} = read()
    assert asked() == [3, 4, 4]
  end

  test "when every route has stepped back, the first still leaves time for the next", ctx do
    step_two_back(ctx)
    configure(ctx, Enum.take(routes(), 2))
    script(2, "eth_getBalance", [], {:answer, "0x20"})

    assert %{"result" => "0x20"} = read()
    assert asked() == [3, 5, 2]
  end

  for {what, method, declared} <- [
        {"method", "eth_getBalance", %{unsupported_methods: ["eth_getBalance"]}},
        {"block range", "eth_getLogs", %{limits: %{max_block_range: 7}}}
      ] do
    test "a provider that doesn't serve the #{what} leaves the split between stepped-back routes",
         ctx do
      method = unquote(method)
      step_two_back(ctx, method)
      [first, second, {fleet, n, _}] = routes()
      declared = %{capabilities: unquote(Macro.escape(declared))}
      configure(ctx, [first, second, {fleet, n, declared}], timeouts(method))
      script(2, method, [], {:answer, []})

      assert %{"result" => []} = read(method)
      assert asked(method) == [3, 5, 2]
    end
  end

  test "the read that tries a route again leaves time for one that is still stepped back", ctx do
    began = step_two_back(ctx)
    configure(ctx, Enum.take(routes(), 2))
    script(2, "eth_getBalance", [], {:answer, "0x20"})
    # The first route's ten seconds are over, and the second's have two more to run.
    Process.sleep(max(began + 10_200 - System.monotonic_time(:millisecond), 0))

    assert %{"result" => "0x20"} = read()
    assert asked() == [3, 5, 2]

    # The first route hung again, so it now follows the second, which answered.
    assert %{"result" => "0x20"} = read()
    assert asked() == [3, 6, 2]
  end

  test "a read that began within the ten seconds leaves the next try to a later read", ctx do
    publish(ctx, [
      %{"eth_getBalance" => @hang} | List.duplicate(%{"eth_getBalance" => @answer}, 2)
    ])

    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 2, 0]

    # The second provider refuses after the ten seconds, so the send to the third looks ahead then.
    script(2, "eth_getBalance", [{:after, 1_000, {:status, 503, [], "{}"}}], {:answer, "0x10"})
    Process.sleep(9_500)
    assert %{"result" => "0x10"} = read()
    assert asked() == [2, 3, 1]

    assert %{"result" => "0x10"} = read()
    assert [3, _, _] = asked()
  end

  test "known limit: when a provider hangs on HTTP and WebSocket, no other is asked and neither steps back",
       ctx do
    hang = {:respond, &hang_on_both/2}
    publish(ctx, [%{"eth_getBalance" => {[], hang}}, %{"eth_getBalance" => @answer}])
    connect(ctx)

    for _ <- 1..3, do: assert(%{"error" => _} = read())
    assert asked() == [6, 0]
  end

  test "without the setting, a route that stepped back still has time kept for it", ctx do
    [first, second] = publish(ctx, List.duplicate(%{"eth_getBalance" => @hang}, 2))
    script(1, "eth_getBalance", [], {:answer, "0x10"})
    configure(ctx, [{second, 1, %{}}, {first, 2, %{}}])
    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 2]

    script(1, "eth_getBalance", [], {:hold, :hang})
    set(ctx, false)
    assert [{"p1", kept}, {"p2", left}] = sends(2, fn -> assert %{"error" => _} = read() end)
    assert_in_delta kept, 1_200, 100
    assert_in_delta left, 800, 100

    set(ctx, true)
    assert [{"p1", whole}] = sends(1, fn -> assert %{"error" => _} = read() end)
    assert_in_delta whole, 2_000, 100
  end

  test "without the setting, a route that hangs stays first and its hangs aren't counted", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    set(ctx, nil)
    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [3, 3]

    set(ctx, true)
    assert %{"result" => "0x10"} = read()
    assert asked() == [4, 4]
  end

  test "a reload applies the setting to the next read, and leaves a step back running", ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [2, 3]

    set(ctx, false)
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 4]

    set(ctx, true)
    assert %{"result" => "0x10"} = read()
    assert asked() == [3, 5]
  end

  test "a profile without the setting neither follows, adds to nor ends another's step back",
       ctx do
    publish(ctx, [%{"eth_getBalance" => @hang}, %{"eth_getBalance" => @answer}])
    other = Path.join(Path.dirname(ctx.path), "step-back-off.yml")
    on_exit(fn -> File.rm!(other) end)
    settings = %{try_hung_providers_last: false}
    write(other, "step-back-off", %{31_337 => routes()}, settings)
    read_off = fn -> read("eth_getBalance", "", "priority", "step-back-off/31337") end

    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read_off.())
    for _ <- 1..2, do: assert(%{"result" => "0x10"} = read())
    assert asked() == [4, 4]
    assert %{"result" => "0x10"} = read()
    assert asked() == [4, 5]

    assert %{"result" => "0x10"} = read_off.()
    assert asked() == [5, 6]

    script(1, "eth_getBalance", [], {:answer, "0x20"})
    assert %{"result" => "0x20"} = read_off.()
    assert %{"result" => "0x10"} = read()
  end

  test "one transport of a provider steps back while its other keeps serving", ctx do
    [p1] = publish(ctx, [%{"eth_getBalance" => {[], {:respond, &hang_on_http/2}}}])
    connect(ctx)

    for _ <- 1..3, do: assert(%{"result" => "0x10"} = read())

    calls =
      for %{request: %{"method" => "eth_getBalance"}} = c <- Fleet.drain(p1), do: c.transport

    assert calls == [:http, :ws, :http, :ws, :ws]
  end

  # Three providers, of which the first two step back in turn. Gives the time just after the
  # first one's ten seconds began.
  defp step_two_back(ctx, method \\ "eth_getBalance") do
    publish(ctx, [
      %{method => @hang},
      %{method => {[{:answer, []}, {:answer, []}], {:hold, :hang}}},
      %{method => {[], {:answer, []}}}
    ])

    configure(ctx, routes(), timeouts(method))
    for _ <- 1..2, do: assert(%{"result" => []} = read(method))
    began = System.monotonic_time(:millisecond)
    for _ <- 1..2, do: assert(%{"result" => []} = read(method))
    assert asked(method) == [2, 4, 2]
    began
  end

  defp timeouts(method), do: %{timeouts: %{method => 2_000}}

  # The provider and the milliseconds of each of the `n` sends that `fun` makes and that fail.
  defp sends(n, fun) do
    event = [:lasso, :rpc, :attempt, :terminal]
    test = self()

    :telemetry.attach(
      "step-back-sends",
      event,
      fn _, %{duration_ms: ms}, sent, _ -> send(test, {:sent, sent.provider_id, ms}) end,
      nil
    )

    fun.()

    for _ <- 1..n do
      assert_receive {:sent, provider, ms}, 1_000
      {provider, ms}
    end
  after
    :telemetry.detach("step-back-sends")
  end

  # Gives every provider a WebSocket and waits until each one serves reads.
  defp connect(ctx) do
    fleets = Process.get(:fleets)
    configure(ctx, for({f, n} <- Enum.with_index(fleets, 1), do: {f, n, %{ws_url: f.ws_url}}))

    for %{name: name} <- fleets do
      query = "?transport=ws&provider_override=#{name}"
      connected? = fn -> match?(%{"result" => _}, read("eth_getCode", query)) end
      assert Enum.any?(1..50, fn _ -> connected?.() or Process.sleep(100) != :ok end)
    end
  end

  defp hang_on_http(_request, :http), do: {:hold, :hang}
  defp hang_on_http(_request, :ws), do: {:answer, "0x10"}

  # A held WebSocket request would block the connection, and the fake would miss the next ones.
  defp hang_on_both(_request, :http), do: {:hold, :hang}
  defp hang_on_both(_request, :ws), do: :unanswered

  # A nil `strategy` reads through the URL that names none.
  defp read(
         method \\ "eth_getBalance",
         query \\ "",
         strategy \\ "priority",
         path \\ "public/31337"
       ) do
    [profile, chain] = String.split(path, "/")
    port = LassoWeb.Endpoint.config(:http)[:port]
    route = Enum.join([profile | List.wrap(strategy)] ++ [chain], "/")

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/profile/#{route}#{query}",
        [{"content-type", "application/json"}],
        body(method)
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  # Sent as block polls and gap filling send theirs, which no client can.
  defp system_read(opts \\ []) do
    opts =
      struct!(
        %RequestOptions{strategy: :priority, request_origin: :system, timeout_ms: 2_000},
        opts
      )

    RequestPipeline.execute_via_channels(31_337, "eth_getBalance", [], opts)
  end

  # Closes the client's connection once the first provider has the read.
  defp leave do
    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    body = body("eth_getBalance")

    :ok =
      :gen_tcp.send(socket, [
        "POST /rpc/profile/public/priority/31337 HTTP/1.1\r\nhost: localhost\r\n",
        "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    assert_receive {:fleet, _pid, %{fleet: "p1", action: {:hold, :hang}}}, 1_000
    :ok = :gen_tcp.close(socket)
  end

  defp body(method),
    do: Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params(method)})

  # 46 blocks, as `max_block_range` counts them.
  defp params("eth_getLogs"), do: [%{fromBlock: "0x1", toBlock: "0x2f"}]
  defp params(_method), do: []

  defp pace(n, delay_ms), do: Fleet.pace(Enum.at(Process.get(:fleets), n - 1), delay_ms)

  defp script(n, method, calls, fallback),
    do: Fleet.script(Enum.at(Process.get(:fleets), n - 1), method, calls, fallback)

  defp asked(method \\ "eth_getBalance") do
    calls = Enum.flat_map(Process.get(:fleets), &Fleet.drain/1)
    counts = Enum.frequencies(for %{request: %{"method" => ^method}} = c <- calls, do: c.fleet)
    for n <- 1..length(Process.get(:fleets)), do: Map.get(counts, "p#{n}", 0)
  end

  defp publish(ctx, scripts) do
    fleets =
      for {methods, n} <- Enum.with_index(scripts, 1) do
        fleet = Fleet.start!(self(), "p#{n}")
        for {m, {calls, fallback}} <- methods, do: Fleet.script(fleet, m, calls, fallback)
        fleet
      end

    Process.put(:fleets, fleets)
    configure(ctx, routes())
    # The first read after a boot starts its try late, and a try cut short is no hang.
    assert %{"result" => _} = read("eth_gasPrice")
    fleets
  end

  defp routes,
    do: for({fleet, n} <- Enum.with_index(Process.get(:fleets), 1), do: {fleet, n, %{}})

  defp set(ctx, on?), do: configure(ctx, routes(), %{try_hung_providers_last: on?})

  defp configure(ctx, routes, settings \\ %{}),
    do: write(ctx.path, "public", %{31_337 => routes}, settings)

  # The setting is on unless a test says otherwise, and nil leaves it out of the profile.
  defp write(path, slug, chains, settings \\ %{}) do
    {on?, settings} = Map.pop(settings, :try_hung_providers_last, true)
    {strategy, settings} = Map.pop(settings, :strategy)
    setting = if on? == nil, do: "", else: "try_hung_providers_last: #{on?}\n"
    setting = if strategy, do: setting <> "strategy: #{strategy}\n", else: setting

    chains =
      for {chain_id, routes} <- chains, into: %{} do
        providers =
          for {fleet, n, extra} <- routes do
            Map.merge(extra, %{
              id: fleet.name,
              url: fleet.url,
              priority: n,
              background_observations: false,
              subscribe_new_heads: false
            })
          end

        {"chain-#{chain_id}", Map.merge(settings, %{chain_id: chain_id, providers: providers})}
      end

    config = Jason.encode!(%{chains: chains})
    File.write!(path, "---\nname: #{slug}\nslug: #{slug}\n#{setting}---\n" <> config)
    assert :ok = Commands.reload()
  end
end
