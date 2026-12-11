defmodule Lasso.FleetBuildDistributionTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  test "the same complete documents build the same fleet on a second BEAM node" do
    chain = 991_340

    assert :ok =
             ChainHelper.put_chain("public", chain, %{
               name: "Fleet distribution fixture",
               providers: [
                 %{
                   id: "peer",
                   url: "https://peer.example:4444",
                   __mock__: true,
                   background_observations: false
                 }
               ]
             })

    on_exit(fn -> ChainHelper.remove_chain("public", chain) end)

    {:ok, peer, _node} =
      :peer.start_link(%{
        name: :peer.random_name(~c"fleet"),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [~c"+S", ~c"2"]
      })

    try do
      :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
      {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])
      :ok = :peer.call(peer, URI, :default_port, ["https", 4444])
      documents = ConfigStore.published_fleet().documents
      assert {:ok, local} = Fleet.build(documents)
      assert {:ok, ^local} = :peer.call(peer, Fleet, :build, [documents])
    after
      :ok = :peer.stop(peer)
    end
  end
end
