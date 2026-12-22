defmodule Lasso.BlockSync.ObservationTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.{Observation, Registry}
  alias Lasso.Observations.{HeadComparison, HeadObservation, HeadReference, HeadSnapshot}
  alias Lasso.Observations.HeadComparison.Policy

  @header_window_ms 30_000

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

  test "a height-only report keeps the stored header and window until the header ages out", %{
    chain_id: chain
  } do
    now = System.system_time(:millisecond)

    header = %HeadObservation{
      chain_id: chain,
      instance_id: "peer",
      transport: :http,
      height: 102,
      observed_at_ms: now,
      block_hash: "head-hash",
      sample_interval_ms: 30_000,
      attributes: %{stale_after_ms: 120_000}
    }

    client = %HeadObservation{
      chain_id: chain,
      instance_id: "peer",
      transport: :http,
      height: 102,
      observed_at_ms: now + 251,
      attributes: %{collection: :client}
    }

    assert :ok = Registry.put_observation(header)
    assert :ok = Registry.put_route_observation(client)
    assert_confirmed(chain, now + 251)

    assert :ok = Registry.put_observation(%{client | observed_at_ms: now + 252})
    assert_confirmed(chain, now + 252)

    assert :ok = Registry.put_observation(%{client | observed_at_ms: now + 120_001})

    assert {:ok, %{height: 102, metadata: %{hash: nil}}} =
             Observation.read_transport(chain, "peer", :http, now + 120_002, 1_000)

    rollback = %{client | height: 101, observed_at_ms: now + 120_003}
    assert :ok = Registry.put_observation(rollback)
    assert {:ok, ^rollback} = Registry.get_observation(chain, "peer", :http)
  end

  # A header with hash B at N, a hashless report at N 1 ms before that header's window ends,
  # and no later write. Past the window every reader leaves B out while N stays fresh.
  test "a carried block hash expires on its header's clock while the height stays fresh", %{
    chain_id: chain
  } do
    t0 = System.system_time(:millisecond)
    expiry = t0 + @header_window_ms
    scope = {:scope, chain}

    policy = %Policy{
      block_time_ms: 12_000,
      reference_freshness_ms: @header_window_ms,
      agreement_window_ms: 2_000
    }

    reference = %HeadReference{
      chain_id: chain,
      height: 102,
      revision: 1,
      captured_at_ms: t0,
      scope_id: scope
    }

    head = fn instance, hash, observed_at_ms ->
      %HeadObservation{
        chain_id: chain,
        instance_id: instance,
        transport: :http,
        height: 102,
        observed_at_ms: observed_at_ms,
        block_hash: hash,
        poll_references: [reference],
        attributes: %{collection: :client}
      }
    end

    majority = %HeadSnapshot{
      chain_id: chain,
      scope_id: scope,
      qualification: :qualified,
      reference_height: 102,
      reference_block_hash: "0xaa",
      latest_observed_height: 102,
      support: 2,
      voter_count: 3,
      spread: 0,
      computed_at_ms: t0,
      valid_through_ms: expiry + 1,
      revision: 1,
      supporting_instances: ["a", "b"],
      dissenting_instances: ["minority"]
    }

    derive = fn now_ms ->
      observations = Enum.flat_map(~w(minority a b), &Registry.get_observations(chain, &1))
      HeadComparison.derive(chain, observations, policy, now_ms, 0, scope)
    end

    assess = fn now_ms ->
      Observation.assess_transport(
        chain,
        "minority",
        :http,
        majority,
        2,
        now_ms,
        @header_window_ms
      )
    end

    assert :ok = Registry.put_observation(head.("minority", "0xbb", t0))
    assert :ok = Registry.put_observation(head.("minority", nil, expiry - 1))
    assert :ok = Registry.put_observation(head.("a", "0xaa", expiry - 1))
    assert :ok = Registry.put_observation(head.("b", "0xaa", expiry - 1))

    assert {:ok, %{height: 102, metadata: %{hash: "0xbb"}}} =
             Observation.read_transport(chain, "minority", :http, expiry - 1, @header_window_ms)

    assert %{status: :unknown, reason: :branch_conflict} = assess.(expiry - 1)
    before = derive.(expiry - 1)
    assert %{qualification: :qualified, dissenting_instances: ["minority"]} = before

    assert {:ok, %{height: 102, metadata: %{hash: nil}}} =
             Observation.read_transport(chain, "minority", :http, expiry + 1, @header_window_ms)

    assert %{status: :eligible} = assess.(expiry + 1)
    assert before.valid_through_ms < expiry + 1

    assert %{qualification: :qualified, voter_count: 3, dissenting_instances: []} =
             derive.(expiry + 1)
  end

  defp assert_confirmed(chain, observed_at_ms) do
    assert {:ok, confirmed} = Registry.get_observation(chain, "peer", :http)
    assert confirmed.observed_at_ms == observed_at_ms
    assert confirmed.block_hash == "head-hash"
    assert confirmed.sample_interval_ms == 30_000
    assert %{stale_after_ms: 120_000, collection: :client} = confirmed.attributes
    assert Observation.effective_stale_after_ms(confirmed, 1_000) == 120_000

    assert {:ok, %{metadata: %{hash: "head-hash"}}} =
             Observation.read_transport(chain, "peer", :http, observed_at_ms, 1_000)
  end
end
