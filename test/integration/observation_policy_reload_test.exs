defmodule Lasso.Config.ObservationPolicyReloadTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.BlockSync.Worker
  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Observations.HeadObservation
  alias Lasso.Providers.{Catalog, ProbeCoordinator}

  @moduletag :integration

  defmodule SlowerPolls do
    @behaviour Lasso.Providers.ObservationAdjustment

    @impl true
    def adjust(_profile, _chain, _provider, policy),
      do: %{policy | http_heads_interval_ms: 4_000}
  end

  defmodule Placement do
    @behaviour Lasso.BlockSync.Placement

    @impl true
    def active?(_instance_id), do: :persistent_term.get({__MODULE__, :active})
  end

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_chainId" ->
            Agent.update(opts[:polls], &Map.update!(&1, :identity, fn n -> n + 1 end))
            "0x" <> Integer.to_string(opts[:chain_id], 16)

          "eth_blockNumber" ->
            Agent.update(opts[:polls], &Map.update!(&1, :heads, fn n -> n + 1 end))
            "0x64"

          _ ->
            "0x0"
        end

      send_resp(
        conn,
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      )
    end
  end

  test "file-profile reload starts and stops physical head polling with observation demand" do
    %{chain_id: chain_id, slug: slug, other_slug: other_slug, root: root, url: url, polls: polls} =
      boot("observation-reload")

    write_profile(root, slug, chain_id, url, false)
    assert :ok = ConfigStore.reload()
    instance_id = Catalog.lookup_instance_id(slug, chain_id, "rpc")
    assert is_binary(instance_id)

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?({:ok, %{mode: :standby, http_status: nil}}, Worker.get_status(chain_id, instance_id))
    end)

    probe = GenServer.whereis(ProbeCoordinator.via_name(chain_id))
    assert is_pid(probe)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Map.has_key?(:sys.get_state(probe).instances, instance_id)
    end)

    send(probe, :tick)
    Process.sleep(300)
    assert Agent.get(polls, & &1) == %{heads: 0, identity: 0}

    write_profile(root, slug, chain_id, url, true, 1_000, nil, 1_000)
    assert :ok = ConfigStore.reload()

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?(
        {:ok, %{mode: :http_only, config: %{poll_interval_ms: 1_000}}},
        Worker.get_status(chain_id, instance_id)
      )
    end)

    Lasso.Test.Eventually.assert_eventually(fn -> Agent.get(polls, & &1.heads) > 0 end)
    Lasso.Test.Eventually.assert_eventually(fn -> Agent.get(polls, & &1.identity) > 0 end)

    write_same_profile_shared_instance(root, slug, chain_id, url)
    assert :ok = ConfigStore.reload()
    assert Catalog.lookup_instance_id(slug, chain_id, "rpc2") == instance_id

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?(
        {:ok, %{mode: :http_only, config: %{poll_interval_ms: 2_000}}},
        Worker.get_status(chain_id, instance_id)
      )
    end)

    before_shared_poll = Agent.get(polls, & &1)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Agent.get(polls, & &1.heads) > before_shared_poll.heads
    end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Agent.get(polls, & &1.identity) > before_shared_poll.identity
    end)

    write_profile(root, slug, chain_id, url, true, 1_000, nil, 1_000)
    assert :ok = ConfigStore.reload()

    write_profile(root, other_slug, chain_id, url, true, 5_000, 2_000)
    assert :ok = ConfigStore.reload()
    assert Catalog.lookup_instance_id(other_slug, chain_id, "rpc") == instance_id

    assert {:ok, %{config: %{poll_interval_ms: 1_000}}} =
             Worker.get_status(chain_id, instance_id)

    write_profile(root, slug, chain_id, url, false, 1_000, nil, 1_000)
    assert :ok = ConfigStore.reload()

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?(
        {:ok, %{mode: :http_only, config: %{poll_interval_ms: 2_000}}},
        Worker.get_status(chain_id, instance_id)
      )
    end)

    write_profile(root, other_slug, chain_id, url, true, 5_000, 1)
    assert {:error, _reason} = ConfigStore.reload()
    assert {:ok, %{config: %{poll_interval_ms: 2_000}}} = Worker.get_status(chain_id, instance_id)

    write_profile(root, other_slug, chain_id, url, false, 5_000, 2_000)
    assert :ok = ConfigStore.reload()

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?({:ok, %{mode: :standby, http_status: nil}}, Worker.get_status(chain_id, instance_id))
    end)

    stopped_count = Agent.get(polls, & &1)
    Process.sleep(2_200)
    assert Agent.get(polls, & &1) == stopped_count
  end

  test "a host placement decides which node polls, and topology changes move the work" do
    %{chain_id: chain_id, slug: slug, root: root, url: url, polls: polls} = boot("placement")
    :persistent_term.put({Placement, :active}, false)
    Application.put_env(:lasso, Worker, placement: Placement)

    on_exit(fn ->
      Application.delete_env(:lasso, Worker)
      :persistent_term.erase({Placement, :active})
    end)

    write_profile(root, slug, chain_id, url, true)
    assert :ok = ConfigStore.reload()
    instance_id = Catalog.lookup_instance_id(slug, chain_id, "rpc")
    Process.sleep(1_500)
    assert Agent.get(polls, & &1.heads) == 0

    :persistent_term.put({Placement, :active}, true)
    Phoenix.PubSub.broadcast(Lasso.PubSub, "cluster:topology", {:topology_event, %{}})
    Lasso.Test.Eventually.assert_eventually(fn -> Agent.get(polls, & &1.heads) > 0 end)

    :persistent_term.put({Placement, :active}, false)
    Phoenix.PubSub.broadcast(Lasso.PubSub, "cluster:topology", {:topology_event, %{}})

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?({:ok, %{mode: nil, http_status: nil}}, Worker.get_status(chain_id, instance_id))
    end)

    stopped_count = Agent.get(polls, & &1.heads)
    Process.sleep(1_500)
    assert Agent.get(polls, & &1.heads) == stopped_count
  end

  test "a placed worker shares its observations and a worker placed elsewhere keeps the newest" do
    %{chain_id: chain_id, slug: slug, root: root, url: url} = boot("shared")
    :persistent_term.put({Placement, :active}, false)
    Application.put_env(:lasso, Worker, placement: Placement)

    on_exit(fn ->
      Application.delete_env(:lasso, Worker)
      :persistent_term.erase({Placement, :active})
    end)

    write_profile(root, slug, chain_id, url, true)
    assert :ok = ConfigStore.reload()
    instance_id = Catalog.lookup_instance_id(slug, chain_id, "rpc")
    topic = "block_sync:shared:#{chain_id}:#{instance_id}"
    now = System.system_time(:millisecond)

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?({:ok, %{mode: nil}}, Worker.get_status(chain_id, instance_id))
    end)

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      topic,
      {:shared_head_observation, shared(chain_id, instance_id, 101, now)}
    )

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      topic,
      {:shared_head_observation, shared(chain_id, instance_id, 100, now - 1_000)}
    )

    assert {:ok, _status} = Worker.get_status(chain_id, instance_id)
    assert {:ok, %{height: 101}} = BlockSyncRegistry.get_observation(chain_id, instance_id, :http)

    Phoenix.PubSub.subscribe(Lasso.PubSub, topic)
    :persistent_term.put({Placement, :active}, true)
    Phoenix.PubSub.broadcast(Lasso.PubSub, "cluster:topology", {:topology_event, %{}})

    assert_receive {:shared_head_observation,
                    %HeadObservation{instance_id: ^instance_id, height: 100}},
                   5_000
  end

  test "a host adjustment rewrites each reference's policy before upstreams coalesce" do
    %{chain_id: chain_id, slug: slug, root: root, url: url} = boot("adjusted")
    Application.put_env(:lasso, Lasso.Providers.ObservationPolicy, adjustment: SlowerPolls)
    on_exit(fn -> Application.delete_env(:lasso, Lasso.Providers.ObservationPolicy) end)

    write_profile(root, slug, chain_id, url, true)
    assert :ok = ConfigStore.reload()
    instance_id = Catalog.lookup_instance_id(slug, chain_id, "rpc")

    Lasso.Test.Eventually.assert_eventually(fn ->
      match?(
        {:ok, %{mode: :http_only, config: %{poll_interval_ms: 4_000}}},
        Worker.get_status(chain_id, instance_id)
      )
    end)
  end

  defp shared(chain_id, instance_id, height, observed_at_ms) do
    {:ok, observation} =
      HeadObservation.new(%{
        chain_id: chain_id,
        instance_id: instance_id,
        transport: :http,
        height: height,
        observed_at_ms: observed_at_ms
      })

    observation
  end

  defp boot(prefix) do
    chain_id = 730_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    slug = "#{prefix}-#{chain_id}"
    other_slug = "observation-other-#{chain_id}"
    root = Path.join(System.tmp_dir!(), slug)
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "public.yml"),
      "---\nname: Public\nslug: public\n---\nchains: {}\n"
    )

    polls = start_supervised!({Agent, fn -> %{heads: 0, identity: 0} end})
    ref = {:observation_reload, chain_id}
    {:ok, _} = Plug.Cowboy.http(Upstream, [chain_id: chain_id, polls: polls], ref: ref, port: 0)
    url = "http://127.0.0.1:#{:ranch.get_port(ref)}"

    %{backend_module: original_backend_module, backend_state: original_backend_state} =
      :sys.get_state(ConfigStore)

    original_client = Application.get_env(:lasso, :http_client)

    on_exit(fn ->
      :sys.replace_state(ConfigStore, fn state ->
        %{state | backend_module: original_backend_module, backend_state: original_backend_state}
      end)

      ConfigStore.reload()
      Application.put_env(:lasso, :http_client, original_client)
      Plug.Cowboy.shutdown(ref)
      File.rm_rf!(root)
    end)

    {:ok, backend_state} =
      FileBackend.init(profiles_dir: root, legacy_config_path: root <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend_state}
    end)

    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    %{chain_id: chain_id, slug: slug, other_slug: other_slug, root: root, url: url, polls: polls}
  end

  defp write_profile(
         root,
         slug,
         chain_id,
         url,
         enabled?,
         interval_ms \\ 1_000,
         override_ms \\ nil,
         identity_ms \\ 0
       ) do
    provider_override =
      if override_ms,
        do: "        observation_overrides:\n          http_heads_interval_ms: #{override_ms}\n",
        else: ""

    File.write!(Path.join(root, "#{slug}.yml"), """
    ---
    name: Observation Reload
    slug: #{slug}
    ---
    chains:
      test:
        chain_id: #{chain_id}
        monitoring:
          background_observations: #{enabled?}
          http_heads_interval_ms: #{interval_ms}
          http_backup_interval_ms: 3000
          chain_identity_interval_ms: #{identity_ms}
          evidence_freshness_ms: 5000
        websocket:
          subscribe_new_heads: false
        providers:
          - id: rpc
            url: #{url}
    #{provider_override}
    """)
  end

  defp write_same_profile_shared_instance(root, slug, chain_id, url) do
    File.write!(Path.join(root, "#{slug}.yml"), """
    ---
    name: Observation Reload
    slug: #{slug}
    ---
    chains:
      test:
        chain_id: #{chain_id}
        monitoring:
          background_observations: true
          http_heads_interval_ms: 5000
          http_backup_interval_ms: 15000
          chain_identity_interval_ms: 1000
          evidence_freshness_ms: 5000
        websocket:
          subscribe_new_heads: false
        providers:
          - id: rpc
            url: #{url}
            observation_overrides:
              background_observations: false
          - id: rpc2
            url: #{url}/
            observation_overrides:
              http_heads_interval_ms: 2000
    """)
  end
end
