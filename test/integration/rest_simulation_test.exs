defmodule Lasso.RestSimulationTest do
  @moduledoc """
  Stages the ways a rest starts, lengthens, ends and carries over, as docs/RESTS.md writes
  them, against fake upstreams that hold each request until the test answers it. Every
  family draws its sizes and waits from the ExUnit seed, and a failure names the seed, the
  round and what was drawn. `REST_SIM_ROUNDS` sets how many rounds each family runs.
  """
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @moduletag :integration
  @moduletag :rest_simulation
  @moduletag timeout: 900_000

  @other_profile "rest-simulation"

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      [name, chain] = conn.path_info
      kind = Lasso.RestSimulationTest.kind(request["method"])
      # Read before the test hears of the ask, so a mode it sets next can't change this answer.
      mode = Agent.get(opts[:modes], &Map.get(&1, {name, kind}, :ok))
      send(opts[:observer], {:asked, name, chain, kind, System.monotonic_time(:millisecond)})

      mode =
        case mode do
          :hold ->
            send(opts[:observer], {:held, name, chain, self()})

            receive do
              {:release, mode} -> mode
            after
              5_000 -> :ok
            end

          mode ->
            mode
        end

      {status, headers, payload} = Lasso.RestSimulationTest.reply(mode, name, chain, kind)

      conn =
        Enum.reduce(headers, conn, fn {key, value}, conn -> put_resp_header(conn, key, value) end)

      send_resp(
        conn,
        status,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
    end
  end

  defmodule WsUpstream do
    def init(req, state) do
      binding = &:cowboy_req.binding(&1, req)

      {:cowboy_websocket, req,
       Map.merge(state, %{name: binding.(:name), chain: binding.(:chain)})}
    end

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)
      kind = Lasso.RestSimulationTest.kind(request["method"])
      mode = Agent.get(state.modes, &Map.get(&1, {state.name, kind}, :ok))
      at = System.monotonic_time(:millisecond)
      send(state.observer, {:asked, state.name, state.chain, kind, at})

      {_status, _headers, payload} =
        Lasso.RestSimulationTest.reply(mode, state.name, state.chain, kind)

      frame = Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]})
      {:reply, {:text, Jason.encode!(frame)}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}
    def websocket_info(_message, state), do: {:ok, state}
  end

  def kind("eth_chainId"), do: :probe
  def kind("eth_blockNumber"), do: :head
  def kind("eth_getBalance"), do: :read
  def kind(_method), do: :other

  def reply(:ok, name, chain, kind), do: {200, [], %{result: result(name, chain, kind)}}
  def reply({:busy, nil}, _name, _chain, _kind), do: {429, [], %{error: busy(%{})}}

  def reply({:busy, wait_ms}, _name, _chain, _kind),
    do: {429, [], %{error: busy(%{data: %{retry_after_ms: wait_ms}})}}

  def reply({:busy_s, seconds}, _name, _chain, _kind),
    do: {429, [{"retry-after", Integer.to_string(seconds)}], %{error: busy(%{})}}

  def reply(:spent, _name, _chain, _kind) do
    {402, [],
     %{
       error: %{
         code: 402,
         event: -33_000,
         message: "Payment Required",
         details: "You have reached your daily credit limit."
       }
     }}
  end

  def reply(:spent_in_200, _name, _chain, _kind),
    do: {200, [], %{error: %{code: -32_000, message: "daily request limit exceeded"}}}

  defp busy(fields), do: Map.merge(%{code: -32_005, message: "Too many requests"}, fields)

  defp result(_name, chain, :probe), do: "0x" <> Integer.to_string(String.to_integer(chain), 16)
  defp result(name, _chain, :read), do: %{"first" => "0x1", "second" => "0x2"}[name]
  defp result(_name, _chain, _kind), do: "0x100"

  defmodule HeadCheckHold do
    @moduledoc false
    # A host capacity policy that holds one head check of one chain's first provider, in the
    # attempt's own process, until the test releases it.
    @behaviour Lasso.RPC.ProviderCapacity

    def arm(chain) do
      ref = make_ref()
      armed = :atomics.new(1, [])
      :atomics.put(armed, 1, 1)
      :persistent_term.put({__MODULE__, chain}, {self(), ref, armed})
      ref
    end

    @impl true
    def acquire(:dispatch, %{origin: :system, provider_id: "first", chain_id: chain}) do
      case :persistent_term.get({__MODULE__, chain}, nil) do
        {test, ref, armed} ->
          if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
            send(test, {:held_head_check, ref, self()})

            receive do
              {:release, ^ref} -> :ok
            after
              5_000 -> :ok
            end
          end

        nil ->
          :ok
      end

      {:ok, nil}
    end

    def acquire(_kind, _facts), do: {:ok, nil}

    @impl true
    def release(_lease), do: :ok
  end

  setup do
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)

    {:ok, modes} = Agent.start_link(fn -> %{} end)
    ref = {__MODULE__, System.unique_integer([:positive])}
    {:ok, _} = Plug.Cowboy.http(Upstream, [modes: modes, observer: self()], ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    ws_client = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, ws_client) end)

    ws_ref = {__MODULE__, :ws, System.unique_integer([:positive])}
    routes = [{"/:name/:chain", WsUpstream, %{modes: modes, observer: self()}}]
    dispatch = :cowboy_router.compile([{:_, routes}])
    {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ws_ref) end)

    %{
      modes: modes,
      base: "http://127.0.0.1:#{:ranch.get_port(ref)}",
      ws_base: "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}"
    }
  end

  describe "a provider that keeps refusing" do
    test "rests by the doubling schedule over HTTP and WebSocket, and one answer resets it",
         ctx do
      for round <- 1..rounds(), transport <- [:http, :ws] do
        start_round(ctx, 1, round)
        wait = Enum.random([nil, 400, 700])
        note = note(round, transport: transport, asked_ms: wait)
        first = if transport == :ws, do: {"first", :ws}, else: "first"
        # A successful HTTP head check would reset the refusal count between reads.
        chain = chain(ctx, [first, "second"], background_observations: false)
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"
        drain(chain, "first", :read)

        set(ctx, "first", :read, {:busy, wait})
        asks = asks_while_reading(chain, 2_600)
        gaps = gaps(asks)
        expected = for step <- 0..(length(gaps) - 1)//1, do: rest_ms(wait, step)
        assert length(asks) >= 3, "#{note}: asked #{length(asks)} times, gaps #{inspect(gaps)}"

        assert within?(gaps, expected),
               "#{note}: gaps #{inspect(gaps)}, rules #{inspect(expected)}"

        set(ctx, "first", :read, :ok)
        assert eventually_answered_by(chain, "first", 2_500), "#{note}: never served again"

        set(ctx, "first", :read, {:busy, wait})
        drain(chain, "first", :read)
        asks = asks_while_reading(chain, rest_ms(wait, 0) + 250)

        assert within?(gaps(asks), [rest_ms(wait, 0)]),
               "#{note}: after an answer, gaps #{inspect(gaps(asks))}, rules [#{rest_ms(wait, 0)}]"
      end
    end
  end

  describe "answers already in flight when a refusal lands" do
    test "never end the rest that refusal began", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 2, round)
        {held, wait} = {Enum.random(2..8), Enum.random([700, 1_000])}
        note = note(round, held: held, asked_ms: wait)
        chain = chain(ctx, ["first", "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        set(ctx, "first", :read, :hold)
        reads = for _ <- 1..held, do: Task.async(fn -> answered_by(chain) end)
        {refused, answered} = List.pop_at(held(chain, "first", held), -1)
        send(refused, {:release, {:busy, wait}})
        refused_at = now_ms()
        Process.sleep(30)
        set(ctx, "first", :read, :ok)
        for pid <- answered, do: send(pid, {:release, :ok})

        results = Task.await_many(reads, 10_000)
        assert Enum.count(results, &(&1 == "first")) == held - 1, "#{note}: #{inspect(results)}"

        during = reads_until(chain, refused_at + wait - 150)

        assert Enum.all?(during, &(&1 == "second")),
               "#{note}: an answer sent before the refusal ended its rest: #{inspect(during)}"

        assert eventually_answered_by(chain, "first", 1_500), "#{note}: never served again"
      end
    end
  end

  describe "one burst of refusals" do
    test "counts as one, however late its last refusals arrive", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 3, round)
        {held, late_ms} = {Enum.random(3..8), Enum.random(330..450)}
        note = note(round, held: held, late_ms: late_ms)
        chain = chain(ctx, ["first", "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        set(ctx, "first", :read, :hold)
        reads = for _ <- 1..held, do: Task.async(fn -> answered_by(chain) end)
        [refused | late] = held(chain, "first", held)
        send(refused, {:release, {:busy, nil}})
        Process.sleep(late_ms)
        set(ctx, "first", :read, {:busy, nil})
        for pid <- late, do: send(pid, {:release, {:busy, nil}})
        assert Enum.all?(Task.await_many(reads, 10_000), &(&1 == "second")), note

        Process.sleep(700)
        drain(chain, "first", :read)
        asks = asks_while_reading(chain, 1_300)

        assert within?(gaps(asks), [rest_ms(nil, 1)]),
               "#{note}: the next refusal rested #{inspect(gaps(asks))}, rules [#{rest_ms(nil, 1)}]"
      end
    end
  end

  describe "a probe refused while the breaker is stopped" do
    test "rests the provider until its asked wait runs out", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 4, round)
        seconds = Enum.random([1, 2])
        note = note(round, asked_s: seconds)
        chain = chain(ctx, ["first", "second"], probing: true)
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        probed_at =
          restart_breaker(chain, "first", fn ->
            set(ctx, "first", :probe, {:busy_s, seconds})
            at = next_ask(chain, "first", :probe)
            set(ctx, "first", :probe, :ok)
            Process.sleep(100)
            at
          end)

        during = reads_until(chain, probed_at + seconds * 1_000 - 200)

        assert Enum.all?(during, &(&1 == "second")),
               "#{note}: the rest was dropped: #{inspect(during)}"

        assert eventually_answered_by(chain, "first", 1_500), "#{note}: never served again"
      end
    end
  end

  describe "a breaker restart" do
    test "leaves a read's rest exactly as it was", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 5, round)
        wait = Enum.random(1_200..2_000)
        note = note(round, asked_ms: wait)
        chain = chain(ctx, ["first", "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        set(ctx, "first", :read, {:busy, wait})
        assert answered_by(chain) == "second", note
        refused_at = now_ms()
        set(ctx, "first", :read, :ok)
        restart_breaker(chain, "first")

        during = reads_until(chain, refused_at + wait - 200)

        assert Enum.all?(during, &(&1 == "second")),
               "#{note}: the rest was dropped: #{inspect(during)}"

        assert eventually_answered_by(chain, "first", 1_500), "#{note}: never served again"
      end
    end

    test "leaves a probe's rest from the earlier breaker exactly as it was", ctx do
      for round <- 1..rounds() do
        {note, during, asked, _chain} = refused_after_restart(ctx, 6, round)

        assert asked == [] and Enum.all?(during, &(&1 == "second")),
               "#{note}: asked #{length(asked)} times during a rest that began before the restart, gaps #{inspect(gaps(asked))}"
      end
    end

    test "rests and doubles every refusal that comes after it", ctx do
      for round <- 1..rounds() do
        {note, _during, _asked, chain} = refused_after_restart(ctx, 12, round)
        asked = asks_while_reading(chain, 2_600)
        assert length(asked) >= 3, "#{note}: asked #{length(asked)} times after the rest ran out"

        assert Enum.all?(gaps(asked), &(&1 >= 235)),
               "#{note}: a refusal after the restart left no rest: gaps #{inspect(gaps(asked))}"

        assert doubling?(gaps(asked)),
               "#{note}: refusals after the restart stopped doubling: gaps #{inspect(gaps(asked))}"
      end
    end
  end

  describe "a used-up plan" do
    # Run alone in a new VM as well: the first head check is slow to leave, which is when a
    # send time taken after the attempt starts lands past the refusal.
    @tag :cold
    test "found by a probe holds its hour while head checks are answered", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 7, round)
        hold_ms = Enum.random(1_000..1_500)
        note = note(round, watched_ms: hold_ms)
        chain = chain(%{ctx | base: listener(ctx)}, ["first", "second"], probing: :chain)
        set(ctx, "first", :probe, :spent)
        next_ask(chain, "first", :probe)
        Process.sleep(200)

        during = reads_until(chain, now_ms() + hold_ms)
        assert Enum.all?(during, &(&1 == "second")), "#{note}: the hour ended: #{inspect(during)}"
        assert drain(chain, "first", :read) == [], note
      end
    end

    test "found by a probe answered 200 holds its hour", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 13, round)
        hold_ms = Enum.random(1_000..1_500)
        note = note(round, watched_ms: hold_ms)
        chain = chain(ctx, ["first", "second"], probing: true)
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"
        # A probe already in flight may read this reply, and its refusal holds off the next
        # probe for 30 s, so wait out one probe interval rather than for a new ask.
        set(ctx, "first", :probe, :spent_in_200)
        Process.sleep(2_500)

        during = reads_until(chain, now_ms() + hold_ms)

        assert Enum.all?(during, &(&1 == "second")),
               "#{note}: a probe's used-up reply in a 200 left no hour: #{inspect(during)}"
      end
    end

    test "that refuses every request holds its hour through head checks and probes", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 8, round)
        hold_ms = Enum.random(2_500..3_500)
        note = note(round, watched_ms: hold_ms)
        chain = chain(ctx, ["first", "second"], probing: true)
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        for kind <- [:read, :head, :probe], do: set(ctx, "first", kind, :spent)
        assert answered_by(chain) == "second", note
        drain(chain, "first", :read)

        during = reads_until(chain, now_ms() + hold_ms)
        assert Enum.all?(during, &(&1 == "second")), "#{note}: the hour ended: #{inspect(during)}"
        assert drain(chain, "first", :read) == [], note
      end
    end
  end

  describe "a head check whose attempt started before a used-up refusal" do
    test "ends nothing when its bytes leave and it is answered after the hour began", ctx do
      Application.put_env(:lasso, :provider_capacity, HeadCheckHold)
      on_exit(fn -> Application.delete_env(:lasso, :provider_capacity) end)

      for round <- 1..rounds() do
        start_round(ctx, 11, round)
        {tries, during} = stalled_head_check(ctx, round, 1)

        assert Enum.all?(during, &(&1 == "second")),
               "#{note(round, tries: tries)}: a head check that started before the hour ended it: #{inspect(Enum.frequencies(during))}"
      end
    end
  end

  describe "an instance removed and added again at the same URL" do
    test "inherits no rest from the instance it replaces", ctx do
      inherited =
        for round <- 1..rounds(),
            source <- [:read, :probe, :stopped_probe, :paused_read],
            not served_after_reuse?(ctx, round, source),
            do: note(round, refused_by: source)

      assert inherited == [],
             "the new instance inherited the old one's rest: #{inspect(inherited)}"
    end
  end

  describe "two profiles sharing a provider" do
    test "both see a rest end at once", ctx do
      for round <- 1..rounds() do
        start_round(ctx, 10, round)
        wait = Enum.random(2_000..3_000)
        note = note(round, asked_ms: wait)
        chain = chain(ctx, ["first", "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

        :ok =
          ChainHelper.put_chain(@other_profile, chain, %{
            display_name: "Rest simulation",
            providers: []
          })

        on_exit(fn -> ChainHelper.remove_chain(@other_profile, chain) end)
        attrs = provider(ctx, "first", chain, 1, false)
        assert {:ok, "first"} = Providers.add_provider(@other_profile, chain, attrs, [])

        assert Catalog.lookup_instance_id(@other_profile, chain, "first") ==
                 Catalog.lookup_instance_id("public", chain, "first"),
               "#{note}: not one instance"

        assert eventually(fn -> answered_by(chain, @other_profile) == "first" end), note

        set(ctx, "first", :read, {:busy, wait})
        assert answered_by(chain) == "second", note
        set(ctx, "first", :read, :ok)
        Process.sleep(50)
        assert answered_by(chain, @other_profile) == "first", note

        assert answered_by(chain) == "first",
               "#{note}: one profile still rests after an answer in the other ended the rest"
      end
    end
  end

  defp rounds, do: String.to_integer(System.get_env("REST_SIM_ROUNDS", "2"))

  defp start_round(ctx, family, round) do
    Agent.update(ctx.modes, fn _ -> %{} end)
    flush()
    :rand.seed(:exsss, {ExUnit.configuration()[:seed], family, round})
  end

  defp flush do
    receive do
      {:asked, _, _, _, _} -> flush()
      {:held, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp note(round, drawn),
    do: "seed #{ExUnit.configuration()[:seed]} round #{round} #{inspect(drawn)}"

  defp rest_ms(asked_ms, 0), do: asked_ms || 250
  defp rest_ms(asked_ms, step), do: max(asked_ms || 0, min(250 * Integer.pow(2, step), 600_000))

  defp within?(gaps, expected) do
    length(gaps) == length(expected) and
      Enum.all?(Enum.zip(gaps, expected), fn {gap, rest} ->
        gap >= rest - 15 and gap <= rest + 180
      end)
  end

  defp doubling?(gaps),
    do: gaps |> Enum.chunk_every(2, 1, :discard) |> Enum.all?(fn [a, b] -> b >= a * 1.6 end)

  defp gaps(asks),
    do: asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

  defp set(ctx, name, kind, mode), do: Agent.update(ctx.modes, &Map.put(&1, {name, kind}, mode))

  defp asks_while_reading(chain, duration_ms) do
    reads_until(chain, now_ms() + duration_ms)
    drain(chain, "first", :read)
  end

  defp reads_until(chain, deadline, acc \\ []) do
    if acc != [] and now_ms() >= deadline do
      Enum.reverse(acc)
    else
      answer = answered_by(chain)
      Process.sleep(20)
      reads_until(chain, deadline, [answer | acc])
    end
  end

  defp eventually_answered_by(chain, name, within_ms),
    do: eventually(fn -> answered_by(chain) == name end, within_ms)

  defp eventually(check, within_ms \\ 5_000) do
    stop = now_ms() + within_ms

    Enum.reduce_while(Stream.repeatedly(fn -> :tick end), false, fn _, _ ->
      cond do
        check.() -> {:halt, true}
        now_ms() > stop -> {:halt, false}
        true -> Process.sleep(20) && {:cont, false}
      end
    end)
  end

  defp drain(chain, name, kind), do: drain(Integer.to_string(chain), name, kind, [])

  defp drain(chain, name, kind, acc) do
    receive do
      {:asked, ^name, ^chain, ^kind, at} -> drain(chain, name, kind, [at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp next_ask(chain, name, kind) do
    drain(chain, name, kind)
    chain = Integer.to_string(chain)

    receive do
      {:asked, ^name, ^chain, ^kind, at} -> at
    after
      5_000 -> flunk("#{name} was not asked for #{kind}")
    end
  end

  defp held(chain, name, count) do
    chain = Integer.to_string(chain)

    for _ <- 1..count do
      receive do
        {:held, ^name, ^chain, pid} -> pid
      after
        3_000 -> flunk("fewer than #{count} reads reached #{name}")
      end
    end
  end

  defp chain(ctx, names, opts \\ []) do
    chain = 730_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    probing = Keyword.get(opts, :probing, false)
    probing? = probing == true

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Catalog.build_from_config()
    end)

    monitoring =
      Map.merge(
        if(probing, do: %{chain_identity_interval_ms: 1_000}, else: %{}),
        if(opts[:heads], do: %{probe_interval_ms: 1_000}, else: %{})
      )

    monitoring = Map.merge(monitoring, Map.new(Keyword.take(opts, [:background_observations])))
    settings = %{display_name: "Rest simulation", providers: [], monitoring: monitoring}
    :ok = ChainHelper.put_chain("public", chain, settings)

    for {name, priority} <- Enum.with_index(names, 1) do
      attrs = provider(ctx, name, chain, priority, probing?)
      id = attrs.id
      assert {:ok, ^id} = Providers.add_provider(chain, attrs, validate: false)
    end

    chain
  end

  defp provider(ctx, {name, :ws}, chain, priority, probing?),
    do:
      Map.put(
        provider(ctx, name, chain, priority, probing?),
        :ws_url,
        "#{ctx.ws_base}/#{name}/#{chain}"
      )
      |> Map.delete(:url)

  defp provider(ctx, name, chain, priority, probing?) do
    probing = if probing?, do: %{chain_identity_interval_ms: 1_000}, else: %{}

    Map.merge(
      %{id: name, name: name, priority: priority, url: "#{ctx.base}/#{name}/#{chain}"},
      probing
    )
  end

  defp restart_breaker(chain, name, while_stopped \\ fn -> :ok end) do
    instance_id = Catalog.lookup_instance_id("public", chain, name)
    supervisor = Lasso.Providers.InstanceSupervisor.via_name(instance_id)
    :ok = Supervisor.terminate_child(supervisor, {:circuit, :http})
    result = while_stopped.()
    {:ok, _pid} = Supervisor.restart_child(supervisor, {:circuit, :http})
    # A restarted breaker starts half-open; close it so reads see only the rest.
    breaker = CircuitBreaker.owner({instance_id, :http})
    CircuitBreaker.close(breaker)
    %{state: :closed} = CircuitBreaker.get_state(breaker)
    result
  end

  # Holds a read at the first provider, removes it and adds it again at the same URL, then
  # lets the old instance's read be refused with a used-up plan.
  defp served_after_reuse?(ctx, round, :paused_read) do
    start_round(ctx, 9, round)
    note = note(round, refused_by: :paused_read)
    chain = chain(ctx, ["first", "second"])
    assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"
    instance_id = Catalog.lookup_instance_id("public", chain, "first")

    set(ctx, "first", :read, :hold)
    read = Task.async(fn -> answered_by(chain) end)
    [paused] = held(chain, "first", 1)

    assert :ok = Providers.remove_provider(chain, "first")
    assert eventually(fn -> is_nil(Catalog.lookup_instance_id("public", chain, "first")) end)
    set(ctx, "first", :read, :ok)

    assert {:ok, "first"} =
             Providers.add_provider(chain, provider(ctx, "first", chain, 1, false),
               validate: false
             )

    assert Catalog.lookup_instance_id("public", chain, "first") == instance_id, note
    send(paused, {:release, :spent})
    Task.await(read, 10_000)
    Process.sleep(100)

    eventually_answered_by(chain, "first", 3_000)
  end

  # Rests the first provider by one source, removes it and adds it again at the same URL.
  defp served_after_reuse?(ctx, round, source) do
    start_round(ctx, 9, round)
    note = note(round, refused_by: source)
    chain = chain(ctx, ["first", "second"], probing: true)
    assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"
    instance_id = Catalog.lookup_instance_id("public", chain, "first")

    kind = if source == :read, do: :read, else: :probe
    set(ctx, "first", kind, :spent)

    case source do
      :read ->
        answered_by(chain)

      :probe ->
        next_ask(chain, "first", :probe)

      :stopped_probe ->
        # The breaker stays stopped until the refusal is recorded, so its rest belongs to
        # no breaker lifetime.
        restart_breaker(chain, "first", fn ->
          next_ask(chain, "first", :probe)
          Process.sleep(100)
        end)
    end

    Process.sleep(100)
    assert answered_by(chain) == "second", "#{note}: no rest to inherit"

    assert :ok = Providers.remove_provider(chain, "first")
    assert eventually(fn -> is_nil(Catalog.lookup_instance_id("public", chain, "first")) end)
    set(ctx, "first", kind, :ok)

    assert {:ok, "first"} =
             Providers.add_provider(chain, provider(ctx, "first", chain, 1, true),
               validate: false
             )

    assert Catalog.lookup_instance_id("public", chain, "first") == instance_id, note

    eventually_answered_by(chain, "first", 3_000)
  end

  # A probe rests the first provider, its breaker restarts, and it refuses every read after.
  # Returns what was read and asked until just before the probe's rest runs out.
  defp refused_after_restart(ctx, family, round) do
    start_round(ctx, family, round)
    seconds = Enum.random([2, 3])
    note = note(round, asked_s: seconds)
    chain = chain(ctx, ["first", "second"], probing: true)
    assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"

    set(ctx, "first", :probe, {:busy_s, seconds})
    probed_at = next_ask(chain, "first", :probe)
    set(ctx, "first", :probe, :ok)
    Process.sleep(100)
    assert answered_by(chain) == "second", note

    set(ctx, "first", :read, {:busy, nil})
    restart_breaker(chain, "first")
    drain(chain, "first", :read)
    during = reads_until(chain, probed_at + seconds * 1_000 - 200)
    {note, during, drain(chain, "first", :read), chain}
  end

  # Holds the first provider's next head check after its skip check and before it sends,
  # writes the hour with a probe's used-up refusal, then lets the head check send and answers
  # it. A probe's refusal leaves no route row copy that could hide what the answer does to the
  # store. A try that does not stage this starts again on a new chain.
  defp stalled_head_check(ctx, round, try) do
    note = note(round, try: try)
    Agent.update(ctx.modes, fn _ -> %{} end)
    chain = chain(ctx, ["first", "second"], heads: true, probing: true)
    chain_name = Integer.to_string(chain)
    assert eventually_answered_by(chain, "first", 5_000), "#{note}: never served"
    Process.sleep(1_500)

    ref = HeadCheckHold.arm(chain)

    held =
      receive do
        {:held_head_check, ^ref, pid} -> pid
      after
        5_000 -> flunk("#{note}: no head check reached the first provider")
      end

    drain(chain, "first", :probe)
    set(ctx, "first", :probe, :spent)

    refused? =
      receive do
        {:asked, "first", ^chain_name, :probe, _} -> true
      after
        3_000 -> false
      end

    Process.sleep(100)
    set(ctx, "first", :probe, :ok)
    read = answered_by(chain)
    drain(chain, "first", :head)
    send(held, {:release, ref})

    receive do
      {:asked, "first", ^chain_name, :head, _} when refused? and read == "second" ->
        Process.sleep(200)
        {try, reads_until(chain, now_ms() + 1_000)}
    after
      2_000 ->
        if try < 4,
          do: stalled_head_check(ctx, round, try + 1),
          else:
            flunk(
              "#{note}: not staged in four tries; probe refused #{refused?}, read got #{inspect(read)}"
            )
    end
  end

  # A provider at a new address, so its first head check and probe open new connections.
  defp listener(ctx) do
    ref = {__MODULE__, System.unique_integer([:positive])}
    {:ok, _} = Plug.Cowboy.http(Upstream, [modes: ctx.modes, observer: self()], ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    "http://127.0.0.1:#{:ranch.get_port(ref)}"
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp answered_by(chain, profile \\ "public") do
    path =
      if profile == "public",
        do: "/rpc/priority/#{chain}",
        else: "/rpc/profile/#{profile}/priority/#{chain}"

    port = LassoWeb.Endpoint.config(:http)[:port]
    params = ["0x0000000000000000000000000000000000000001", "latest"]
    request = %{jsonrpc: "2.0", id: 42, method: "eth_getBalance", params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}#{path}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    case Jason.decode!(response.body) do
      %{"result" => "0x1"} -> "first"
      %{"result" => "0x2"} -> "second"
      other -> other
    end
  end
end
