defmodule Lasso.RPC.HeadRecoveryClusterTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.HeadRecoveryPeer, as: Peer
  alias Lasso.Test.LocalPeers
  @moduletag :integration
  @moduletag timeout: 90_000

  test "BEAM peers repair missed updates and recover after complete application state loss" do
    [a, b] = LocalPeers.start(2, "headrecovery")
    key = {"public", 56}
    for member <- [a, b], do: assert(:ok == :erpc.call(member, Peer, :configure, [key]))
    :ok = :erpc.call(a, Peer, :seed, [key, 100])
    eventually(fn -> match?(%{height: 100}, :erpc.call(b, Peer, :hint, [key])) end)
    assert [] == :erpc.call(b, Peer, :floor, [key])

    :ok = :erpc.call(b, Peer, :notifications, [false])
    :ok = :erpc.call(a, Peer, :seed, [key, 101])
    eventually(fn -> match?(%{height: 101}, :erpc.call(a, Peer, :hint, [key])) end)
    assert %{height: 100} = :erpc.call(b, Peer, :hint, [key])
    :ok = :erpc.call(b, Peer, :notifications, [true])
    eventually(fn -> match?(%{height: 101}, :erpc.call(b, Peer, :hint, [key])) end)

    assert true == :erpc.call(b, Peer, :restart_worker, [])
    :ok = :erpc.call(b, Peer, :configure, [key])
    assert %{height: 101} = :erpc.call(b, Peer, :hint, [key])
    old_generation = :erpc.call(a, Peer, :generation, [])
    :ok = :erpc.call(a, Application, :stop, [:lasso])
    assert %{height: 101} = :erpc.call(b, Peer, :hint, [key])
    assert {:ok, _} = :erpc.call(a, Application, :ensure_all_started, [:lasso])
    :ok = :erpc.call(a, Peer, :configure, [key])
    assert old_generation != :erpc.call(a, Peer, :generation, [])
    assert [] == :erpc.call(a, Peer, :floor, [key])
    eventually(fn -> match?(%{height: 101}, :erpc.call(a, Peer, :hint, [key])) end)
  end

  test "a peer configured with its scan off shares no floor but still merges its peers' floors" do
    [a, b] = LocalPeers.start(2, "headscan")
    own = {"public", 56}
    peer = {"public", 57}
    :ok = :erpc.call(a, Application, :stop, [:lasso])
    :ok = :erpc.call(a, Application, :put_env, [:lasso, Lasso.RPC.HeadRecovery, [scan: false]])
    assert {:ok, _} = :erpc.call(a, Application, :ensure_all_started, [:lasso])

    for member <- [a, b],
        key <- [own, peer],
        do: assert(:ok == :erpc.call(member, Peer, :configure, [key]))

    :ok = :erpc.call(a, Peer, :seed, [own, 100])
    :ok = :erpc.call(b, Peer, :seed, [peer, 200])
    eventually(fn -> match?(%{height: 200}, :erpc.call(a, Peer, :hint, [peer])) end)
    Process.sleep(250)
    assert nil == :erpc.call(a, Peer, :hint, [own])
    assert nil == :erpc.call(b, Peer, :hint, [own])
  end

  test "a misspelled or non-boolean scan setting fails startup" do
    [a] = LocalPeers.start(1, "headscanbad")
    :ok = :erpc.call(a, Application, :stop, [:lasso])

    for setting <- [[scan?: false], [scan: "false"]] do
      :ok = :erpc.call(a, Application, :put_env, [:lasso, Lasso.RPC.HeadRecovery, setting])
      assert {:error, _} = :erpc.call(a, Application, :ensure_all_started, [:lasso])
    end
  end

  defp eventually(fun, attempts \\ 150)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(40)
      eventually(fun, attempts - 1)
    end
  end
end
