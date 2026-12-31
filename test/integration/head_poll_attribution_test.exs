defmodule Lasso.BlockSync.HeadPollAttributionTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.BlockSync.Worker
  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.{Catalog, InstanceState, ObservationPolicy}

  @moduletag :integration

  # Long enough that only the test's own rounds poll after the worker's first one.
  @interval_ms 60_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      %{"id" => id, "method" => method} = Jason.decode!(bytes)
      if method == "eth_blockNumber", do: send(opts[:owner], {:head_poll, opts[:name]})

      case Agent.get(opts[:answers], & &1[opts[:name]]) do
        :fail -> send_resp(conn, 500, "upstream failed")
        height -> send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: id, result: height}))
      end
    end
  end

  setup do
    chain = 740_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    root = Path.join(System.tmp_dir!(), "head-poll-attribution-#{chain}")
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "public.yml"),
      "---\nname: Public\nslug: public\n---\nchains: {}\n"
    )

    answers = start_supervised!({Agent, fn -> %{a: :fail, b: "0xc8"} end})

    urls =
      Map.new([:a, :b], fn name ->
        ref = {__MODULE__, chain, name}
        opts = [owner: self(), name: name, answers: answers]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        {name, "http://127.0.0.1:#{:ranch.get_port(ref)}"}
      end)

    original_store = :sys.get_state(ConfigStore)
    original_client = Application.get_env(:lasso, :http_client)

    on_exit(fn ->
      TestHelper.restore_config_store_backend(original_store)
      ConfigStore.reload()
      TestHelper.restore_config_store_backend(original_store)
      Application.put_env(:lasso, :http_client, original_client)
      for name <- [:a, :b], do: Plug.Cowboy.shutdown({__MODULE__, chain, name})
      File.rm_rf!(root)
    end)

    {:ok, backend_state} =
      FileBackend.init(profiles_dir: root, legacy_config_path: root <> "/absent")

    :sys.replace_state(
      ConfigStore,
      &%{&1 | backend_module: FileBackend, backend_state: backend_state}
    )

    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    # A poll goes out under the first profile that may poll the instance, so `first` carries A's
    # polls and `second` keeps A active after `first` leaves it.
    ctx = %{chain: chain, root: root, urls: urls, answers: answers}
    ctx = Map.merge(ctx, %{first: "attribution-1-#{chain}", second: "attribution-2-#{chain}"})
    write_profile(ctx, ctx.first, :a, true)
    write_profile(ctx, ctx.second, :a, true)
    assert :ok = ConfigStore.reload()
    instance = Catalog.lookup_instance_id(ctx.first, chain, "rpc")
    assert Catalog.lookup_instance_id(ctx.second, chain, "rpc") == instance
    assert ObservationPolicy.polls_heads?(ctx.first, chain, "rpc")
    assert ObservationPolicy.polls_heads?(ctx.second, chain, "rpc")

    # The worker's own first poll fails, and a second one leaves A degraded.
    assert_receive {:head_poll, :a}, 5_000
    ctx = Map.put(ctx, :instance, instance)
    Lasso.Test.Eventually.assert_eventually(fn -> evidence(ctx).failures == 1 end)
    pause_polls(ctx)
    {round, owner} = plan_poll(ctx)
    send(owner, :run)
    assert_receive {:round_answer, ^round, ^instance, @interval_ms, :error}, 5_000
    assert_receive {:head_poll, :a}
    assert evidence(ctx) == %{height: nil, health: :degraded, failures: 2}

    ctx
  end

  test "another upstream's height after a reload leaves the planned one's evidence alone", ctx do
    before = evidence(ctx)
    {round, owner} = plan_poll(ctx)
    repoint_first_profile(ctx, owner)
    assert {run_poll(ctx, round, owner), evidence(ctx)} == {{:b, :error}, before}
  end

  test "another upstream's error after a reload leaves the planned one's evidence alone", ctx do
    set_answer(ctx, :a, "0x64")
    {round, owner} = plan_poll(ctx)
    assert run_poll(ctx, round, owner) == {:a, {:ok, 100}}
    before = evidence(ctx)
    assert before == %{height: 100, health: :healthy, failures: 0}

    set_answer(ctx, :b, :fail)
    {round, owner} = plan_poll(ctx)
    repoint_first_profile(ctx, owner)
    assert {run_poll(ctx, round, owner), evidence(ctx)} == {{:b, :error}, before}
  end

  test "a reload that keeps the route still credits the planned upstream", ctx do
    {round, owner} = plan_poll(ctx)
    write_profile(ctx, ctx.first, :a, true, "Renamed")
    assert :ok = ConfigStore.reload()
    assert {:ok, %{name: "Renamed"}} = ConfigStore.get_profile(ctx.first)
    set_answer(ctx, :a, "0x64")
    assert run_poll(ctx, round, owner) == {:a, {:ok, 100}}
    assert evidence(ctx) == %{height: 100, health: :healthy, failures: 0}

    set_answer(ctx, :a, :fail)
    {round, owner} = plan_poll(ctx)
    assert run_poll(ctx, round, owner) == {:a, :error}
    assert evidence(ctx).failures == 1
  end

  # Holds each of the worker's polls between its plan and its request, then runs the real one.
  defp pause_polls(ctx) do
    test = self()

    :sys.replace_state(Worker.via(ctx.chain, ctx.instance), fn worker ->
      run = worker.http_strategy.poll_runner

      paused = fn plan ->
        send(test, {:planned, self(), plan})
        receive do: (:run -> :ok)
        # The pause doesn't count against the poll's deadline.
        run.(%{plan | deadline_us: System.monotonic_time(:microsecond) + 3_000_000})
      end

      put_in(worker.http_strategy.poll_runner, paused)
    end)
  end

  # Asks the worker for its head as a round does. A round twice its interval makes it due.
  defp plan_poll(ctx) do
    round = make_ref()
    worker = GenServer.whereis(Worker.via(ctx.chain, ctx.instance))
    send(worker, {:block_sync_round, self(), round, 2 * @interval_ms})
    assert_receive {:planned, owner, plan}, 5_000
    assert {plan.profile, plan.provider_id, plan.instance_id} == {ctx.first, "rpc", ctx.instance}
    {round, owner}
  end

  defp run_poll(ctx, round, owner) do
    instance = ctx.instance
    send(owner, :run)
    assert_receive {:round_answer, ^round, ^instance, @interval_ms, answer}, 5_000
    assert_receive {:head_poll, name}
    refute_received {:head_poll, _}
    {name, answer}
  end

  # The reload keeps the worker, because `second` still names A, and the worker keeps its poll.
  defp repoint_first_profile(ctx, owner) do
    worker = GenServer.whereis(Worker.via(ctx.chain, ctx.instance))
    write_profile(ctx, ctx.first, :b, false)
    assert :ok = ConfigStore.reload()
    assert Catalog.lookup_instance_id(ctx.first, ctx.chain, "rpc") not in [nil, ctx.instance]
    assert Catalog.lookup_instance_id(ctx.second, ctx.chain, "rpc") == ctx.instance
    assert GenServer.whereis(Worker.via(ctx.chain, ctx.instance)) == worker

    assert {:ok, %{http_status: %{poll_inflight: true}}} =
             Worker.get_status(ctx.chain, ctx.instance)

    assert Process.alive?(owner)
  end

  # The worker answers the round before it sends itself the height. The first call waits for that
  # send, and the second for the worker to take it in.
  defp evidence(ctx) do
    {:ok, _status} = Worker.get_status(ctx.chain, ctx.instance)
    {:ok, status} = Worker.get_status(ctx.chain, ctx.instance)

    height =
      case BlockSyncRegistry.get_observation(ctx.chain, ctx.instance, :http) do
        {:ok, observation} -> observation.height
        _none -> nil
      end

    %{
      height: height,
      health: InstanceState.read_block_sync_health(ctx.instance).http_status,
      failures: status.http_status && status.http_status.consecutive_failures
    }
  end

  defp set_answer(ctx, name, answer), do: Agent.update(ctx.answers, &Map.put(&1, name, answer))

  # B is not polled for itself, so every head poll it gets was planned for A.
  defp write_profile(ctx, slug, upstream, polled?, name \\ "Attribution") do
    File.write!(Path.join(ctx.root, "#{slug}.yml"), """
    ---
    name: #{name}
    slug: #{slug}
    ---
    chains:
      test:
        chain_id: #{ctx.chain}
        monitoring:
          background_observations: #{polled?}
          http_heads_interval_ms: #{@interval_ms}
          http_backup_interval_ms: #{@interval_ms}
          chain_identity_interval_ms: 0
        websocket:
          subscribe_new_heads: false
        providers:
          - id: rpc
            url: #{ctx.urls[upstream]}
    """)
  end
end
