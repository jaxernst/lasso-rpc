defmodule Lasso.BlockSync.ObservationTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.{Observation, Registry}
  alias Lasso.Observations.{HeadObservation, HeadReference, HeadSnapshot}

  setup do
    chain_id = System.unique_integer([:positive])
    Registry.clear_chain(chain_id)
    on_exit(fn -> Registry.clear_chain(chain_id) end)
    {:ok, chain_id: chain_id}
  end

  test "evaluates freshness against the observation-specific window" do
    now_ms = 1_000_000

    assert Observation.fresh?(
             %{observed_at_ms: now_ms - 19_999, stale_after_ms: 20_000},
             now_ms
           )

    refute Observation.fresh?(
             %{observed_at_ms: now_ms - 20_001, stale_after_ms: 20_000},
             now_ms
           )
  end

  test "accepts the timestamp shape used by dashboard observations" do
    assert Observation.fresh?(%{timestamp: 10_000, stale_after_ms: 5_000}, 15_000)
    refute Observation.fresh?(%{timestamp: 10_000, stale_after_ms: 5_000}, 15_001)
  end

  test "uses the freshness contract stored with a worker observation", %{chain_id: chain_id} do
    instance_id = "stored-freshness"
    observed_at_ms = System.system_time(:millisecond) - 45_000

    :ets.insert(
      :block_sync_registry,
      {{:height, chain_id, instance_id}, {123, observed_at_ms, :http, %{stale_after_ms: 90_000}}}
    )

    assert {:ok, %{height: 123, stale_after_ms: 90_000}} =
             Observation.read(chain_id, instance_id)
  end

  test "route freshness requires matching transport evidence", %{chain_id: chain_id} do
    instance_id = "route-freshness"
    now_ms = System.system_time(:millisecond)

    :ets.insert(:block_sync_registry, {
      {:height, chain_id, instance_id},
      {100, now_ms - 45_000, :http, %{}}
    })

    assert {:ok, %{height: 100}} =
             Observation.read_transport(chain_id, instance_id, :http, now_ms, 90_000)

    assert {:error, {:stale, _}} =
             Observation.read_transport(chain_id, instance_id, :http, now_ms, 10_000)

    assert {:error, :not_found} =
             Observation.read_transport(chain_id, instance_id, :ws, now_ms, 90_000)
  end

  test "rejects observations beyond their stored freshness contract", %{chain_id: chain_id} do
    instance_id = "stale-observation"
    observed_at_ms = System.system_time(:millisecond) - 90_001

    :ets.insert(
      :block_sync_registry,
      {{:height, chain_id, instance_id}, {123, observed_at_ms, :ws, %{stale_after_ms: 90_000}}}
    )

    assert {:error, {:stale, %{height: 123}}} = Observation.read(chain_id, instance_id)
  end

  test "an early advance retains scope references until its full publication", %{chain_id: chain} do
    now = System.system_time(:millisecond)
    scope = {:scope, chain}

    reference = %HeadReference{
      chain_id: chain,
      height: 100,
      revision: 1,
      captured_at_ms: now,
      scope_id: scope
    }

    poll = %HeadObservation{
      chain_id: chain,
      instance_id: "peer",
      transport: :http,
      height: 100,
      observed_at_ms: now,
      poll_references: [reference]
    }

    snapshot = %HeadSnapshot{
      chain_id: chain,
      scope_id: scope,
      qualification: :qualified,
      reference_height: 100,
      latest_observed_height: 100,
      support: 2,
      voter_count: 2,
      spread: 0,
      computed_at_ms: now,
      valid_through_ms: now + 1_000,
      revision: 1,
      supporting_instances: ["peer", "witness"],
      dissenting_instances: []
    }

    assert :ok = Registry.put_observation(poll)
    client = %{poll | height: 102, poll_references: [], attributes: %{collection: :client}}
    assert :ok = Registry.put_route_observation(client)

    assert %{status: :eligible} =
             Observation.assess_transport(chain, "peer", :http, snapshot, 20, now, 1_000)

    enriched = %{client | poll_references: [reference], block_hash: "head-hash"}
    assert :ok = Registry.put_observation(enriched)
    assert {:ok, ^enriched} = Registry.get_observation(chain, "peer", :http)

    rollback = %{poll | observed_at_ms: now + 1}
    assert :ok = Registry.put_observation(rollback)
    assert {:ok, ^rollback} = Registry.get_observation(chain, "peer", :http)
  end

  test "an early write leaves a full observation at the same height and time intact", %{
    chain_id: chain
  } do
    early = %HeadObservation{
      chain_id: chain,
      instance_id: "peer",
      transport: :http,
      height: 102,
      observed_at_ms: System.system_time(:millisecond),
      attributes: %{collection: :client}
    }

    full = %{
      early
      | block_hash: "head-hash",
        sample_interval_ms: 30_000,
        attributes: %{stale_after_ms: 90_000}
    }

    assert :ok = Registry.put_observation(full)
    assert :ok = Registry.put_route_observation(early)
    assert {:ok, ^full} = Registry.get_observation(chain, "peer", :http)
  end
end
