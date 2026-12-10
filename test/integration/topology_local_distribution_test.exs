defmodule Lasso.Cluster.TopologyLocalDistributionTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  test "coverage counts the local VM once and tracks a real peer" do
    # Other integration cases may already have enabled distribution in the test runner.
    # Boot Lasso in its own VM so this transition runs in every suite order.
    code = ~S"""
    ExUnit.start()

    defmodule TopologyDistributionScenario do
      use ExUnit.Case, async: false

      import Lasso.Test.Eventually, only: [assert_eventually: 1]
      alias Lasso.Cluster.Topology

      test "counts local distribution once and tracks the peer lifecycle" do
        Application.load(:lasso)
        endpoint = Application.fetch_env!(:lasso, LassoWeb.Endpoint)
        Application.put_env(:lasso, LassoWeb.Endpoint, Keyword.put(endpoint, :server, false))
        {:ok, _} = Application.ensure_all_started(:lasso)

        assert node() == :nonode@nohost
        assert %{connected: 1, responding: 1, expected: 1} = Topology.get_coverage()

        {_, 0} = System.cmd("epmd", ["-daemon"])
        name = :"lasso_topology_#{System.pid()}@127.0.0.1"
        {:ok, _} = Node.start(name, :longnames)

        try do
          assert node() == name
          assert %{connected: 1, responding: 1, expected: 1} = Topology.get_coverage()
        after
          :ok = Node.stop()
        end

        assert node() == :nonode@nohost
        assert %{connected: 1, responding: 1, expected: 1} = Topology.get_coverage()

        {:ok, _} = Node.start(name, :longnames)

        # Use a named BEAM peer without claiming the runner's LocalCluster boot port.
        {:ok, peer, peer_node} =
          :peer.start_link(%{
            name: :peer.random_name(~c"topology"),
            host: ~c"127.0.0.1",
            longnames: true,
            connection: :standard_io
          })

        try do
          assert Node.connect(peer_node)
          assert_eventually(fn -> Topology.get_coverage().connected == 2 end)
        after
          :ok = :peer.stop(peer)
        end

        assert_eventually(fn -> Topology.get_coverage().connected == 1 end)
      end
    end
    """

    {output, status} =
      System.cmd("mix", ["run", "--no-compile", "--no-start", "-e", code],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end
end
