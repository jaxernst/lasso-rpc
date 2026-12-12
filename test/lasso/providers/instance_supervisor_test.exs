defmodule Lasso.Providers.InstanceSupervisorTest do
  use ExUnit.Case, async: false

  alias Lasso.Testing.ChainHelper
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.{Catalog, InstanceSupervisor, SocketSupervisor}

  @profile "is_test"
  @chain 99

  setup do
    on_exit(fn ->
      ChainHelper.remove_chain(@profile, @chain)
      Catalog.build_from_config()
    end)

    :ok
  end

  describe "start_link/1 with HTTP-only provider" do
    setup do
      register_chain(@profile, @chain, [
        %{id: "http_only", name: "HTTP Only", url: "https://is-test.example.com", priority: 1}
      ])

      Catalog.build_from_config()
      instance_id = Catalog.lookup_instance_id(@profile, @chain, "http_only")

      %{instance_id: instance_id}
    end

    test "starts with HTTP circuit breaker only", %{instance_id: instance_id} do
      pid = GenServer.whereis(InstanceSupervisor.via_name(instance_id))
      assert Process.alive?(pid)

      children = Supervisor.which_children(pid)
      child_ids = Enum.map(children, fn {id, _, _, _} -> id end)

      assert {:circuit, :http} in child_ids
      refute {:circuit, :ws} in child_ids

      assert Catalog.ws_socket_id(instance_id) == nil
    end
  end

  describe "start_link/1 with HTTP+WS provider" do
    setup do
      register_chain(@profile, @chain, [
        %{
          id: "http_ws",
          name: "HTTP+WS",
          url: "https://is-test-ws.example.com",
          ws_url: "wss://is-test-ws.example.com/ws",
          priority: 1
        }
      ])

      Catalog.build_from_config()
      instance_id = Catalog.lookup_instance_id(@profile, @chain, "http_ws")

      %{instance_id: instance_id}
    end

    test "starts its HTTP circuit and attaches to a socket that owns the WS circuit",
         %{instance_id: instance_id} do
      pid = GenServer.whereis(InstanceSupervisor.via_name(instance_id))
      assert Process.alive?(pid)

      child_ids = Enum.map(Supervisor.which_children(pid), fn {id, _, _, _} -> id end)
      assert child_ids == [{:circuit, :http}]

      socket = Catalog.ws_socket_id(instance_id)
      assert socket != instance_id
      socket_pid = GenServer.whereis(SocketSupervisor.via_name(socket))

      socket_children =
        Enum.map(Supervisor.which_children(socket_pid), fn {id, _, _, _} -> id end)

      assert socket_children == [:ws_connection, :subscription_manager, {:circuit, :ws}]
      assert CircuitBreaker.owner({instance_id, :ws}) == {socket, :ws}

      http_breaker = GenServer.whereis(CircuitBreaker.via_name({instance_id, :http}))
      ws_breaker = GenServer.whereis(CircuitBreaker.via_name({socket, :ws}))
      assert :sys.get_state(http_breaker).success_threshold == 2
      assert :sys.get_state(ws_breaker).success_threshold == 1
    end
  end

  describe "start_link/1 with unknown instance_id" do
    test "returns :ignore when instance not in catalog" do
      assert :ignore = InstanceSupervisor.start_link("unknown:fake:000000000000")
    end
  end

  describe "via_name/1" do
    test "returns a Registry via tuple" do
      {:via, Registry, {Lasso.Registry, key}} = InstanceSupervisor.via_name("test:id:abc123")
      assert key == {:instance_supervisor, "test:id:abc123"}
    end
  end

  describe "Registry registration" do
    setup do
      register_chain(@profile, @chain, [
        %{id: "reg_test", name: "Reg", url: "https://is-test-reg.example.com", priority: 1}
      ])

      Catalog.build_from_config()
      instance_id = Catalog.lookup_instance_id(@profile, @chain, "reg_test")

      %{instance_id: instance_id}
    end

    test "registers via Registry on start", %{instance_id: instance_id} do
      assert is_pid(GenServer.whereis(InstanceSupervisor.via_name(instance_id)))
    end

    test "returns error if already started", %{instance_id: instance_id} do
      assert {:error, {:already_started, _}} = InstanceSupervisor.start_link(instance_id)
    end
  end

  # Helpers

  defp register_chain(profile, chain, providers) do
    ChainHelper.put_chain(profile, chain, %{
      chain_id: chain,
      name: "is_test_chain",
      providers: providers
    })
  end
end
