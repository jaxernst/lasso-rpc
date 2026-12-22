defmodule Lasso.RPC.RequestPipelineIntegrationTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag :integration
  @moduletag timeout: 10_000

  alias Lasso.Events.RoutingDecision
  alias Lasso.Core.Support.{CircuitBreaker, CredentialHealth, ErrorClassifier}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{Catalog, ChainIdentity}

  alias Lasso.RPC.{
    AttemptIdentity,
    AttemptProjection,
    AttemptTerminal,
    RequestOptions,
    RequestPipeline,
    RequestTerminal,
    Response
  }

  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Test.RequestTerminals
  alias Lasso.Testing.MockProviderBehavior
  alias LassoWeb.Dashboard.EventStream

  describe "provider limits reported as Invalid Request" do
    @translated_limit "Free tier max block range is 10. Upgrade your plan."
    @alchemy_limit "Under the Free tier plan, you can make eth_getLogs requests with up to a 10 block range. Upgrade to PAYG for expanded block range."

    test "normalizes the upstream envelope and serves the same log window on a peer", %{
      chain: chain
    } do
      filter = %{"fromBlock" => "0x100", "toBlock" => "0x1ff"}
      logs = [%{"blockNumber" => "0x180", "data" => "0x01"}]
      observer = self()

      setup_providers([
        %{
          id: "plan_limited",
          priority: 10,
          background_observations: false,
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(observer, {:limit_attempt, "plan_limited", method, params})
               {:error, JError.new(-32_600, @translated_limit)}
             end}
        },
        %{
          id: "log_peer",
          priority: 20,
          background_observations: false,
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(observer, {:limit_attempt, "log_peer", method, params})
               {:ok, logs}
             end}
        }
      ])

      assert {:ok, response, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 [filter],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert {:ok, ^logs} = Response.Success.decode_result(response)
      assert_receive {:limit_attempt, "plan_limited", "eth_getLogs", [^filter]}
      assert_receive {:limit_attempt, "log_peer", "eth_getLogs", [^filter]}
      assert ctx.request.retries == 1
      assert [limited, peer] = ctx.request.attempted_channels
      assert limited.category == :capability_violation
      assert limited.code == -32_600
      assert peer.outcome == :success
      assert ctx.executed_channel.provider_id == "log_peer"
    end

    test "keeps invalid requests and structural reverts terminal with their original response", %{
      chain: chain
    } do
      cases = [
        {-32_600, "Invalid Request", %{"detail" => "missing method"}, :invalid_request},
        {-32_600, "cannot unmarshal string 'free tier' into Go value", nil, :invalid_request},
        {-32_600, "Invalid params: fromBlock must be a hex quantity, got 'free tier'", nil,
         :invalid_request},
        {-32_600, "Invalid params: fromBlock must be a hex quantity, got 'requires a paid plan'",
         nil, :invalid_request},
        {-32_600,
         "Invalid parameter: fromBlock must be a hex quantity, got 'requires a paid plan'", nil,
         :invalid_request},
        {-32_600, "Invalid param: fromBlock must be a hex quantity, got 'requires a paid plan'",
         nil, :invalid_request},
        {-32_600,
         "Invalid parameters: fromBlock must be a hex quantity, got 'free tier max block range is 10. Upgrade your plan.'",
         nil, :invalid_request},
        {3, @alchemy_limit, nil, :execution_revert},
        {-32_600, @alchemy_limit, "0x08c379a0", :execution_revert}
      ]

      for {{code, message, data, category}, index} <- Enum.with_index(cases) do
        provider_id = "protected_#{index}"
        peer_id = "unused_peer_#{index}"

        setup_providers([
          %{
            id: provider_id,
            priority: 10,
            background_observations: false,
            behavior: {:error, JError.new(code, message, data: data)}
          },
          %{id: peer_id, priority: 20, background_observations: false, behavior: :healthy}
        ])

        assert {:error, error, ctx} =
                 RequestPipeline.execute_via_channels(
                   chain,
                   "eth_call",
                   [%{"to" => "0x0000000000000000000000000000000000000001"}, "latest"],
                   %RequestOptions{
                     profile: "public",
                     provider_override: provider_id,
                     failover_on_override: true,
                     strategy: :priority,
                     timeout_ms: 5_000
                   }
                 )

        assert {error.code, error.message, error.data, error.category} ==
                 {code, message, data, category}

        assert error.retriable? == false
        assert ctx.request.retries == 0
        assert [attempt] = ctx.request.attempted_channels
        assert attempt.channel.provider_id == provider_id
      end
    end

    for {label, message} <- [{"Alchemy", @alchemy_limit}, {"translated", @translated_limit}] do
      test "a sole #{label} range-capped upstream preserves its code, message and data", %{
        chain: chain
      } do
        message = unquote(message)
        data = %{"plan" => "free"}

        setup_providers([
          %{
            id: "sole_plan_limited",
            priority: 10,
            background_observations: false,
            behavior: {:error, JError.new(-32_600, message, data: data)}
          }
        ])

        assert {:error, error, ctx} =
                 RequestPipeline.execute_via_channels(
                   chain,
                   "eth_getLogs",
                   [%{"fromBlock" => "0x100", "toBlock" => "0x1ff"}],
                   %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
                 )

        assert {error.code, error.message, error.data} == {-32_600, message, data}
        assert error.category == :capability_violation
        assert error.resolution.category == :capability_violation
        assert error.resolution.baseline_path == :message_pattern
        assert JError.to_map(error) == %{"code" => -32_600, "message" => message, "data" => data}
        refute Map.has_key?(Jason.decode!(Jason.encode!(error)), "resolution")
        assert length(ctx.request.attempted_channels) == 1
      end
    end
  end

  for {{message, expected}, index} <-
        Enum.with_index([
          {"block range too large", :block_span},
          {"query returned more than 10000 results", :result_volume},
          {"block range too large; query returned more than 10000 results", :unknown},
          {"range not supported", :unknown},
          {"block range too large" <> String.duplicate(" ", 4_100), :unknown}
        ]) do
    test "retains only typed static constraint attribution through routed error #{index}", %{
      chain: chain
    } do
      message = unquote(message)
      expected = unquote(expected)

      setup_providers([
        %{
          id: "constraint_claim",
          priority: 10,
          background_observations: false,
          behavior: {:error, JError.new(-32_000, message)}
        }
      ])

      assert {:error, error, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_call",
                 [%{"to" => "0x0000000000000000000000000000000000000001"}, "latest"],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert error.resolution.constraint_claim == expected
      assert error.category == :capability_violation
      assert length(ctx.request.attempted_channels) == 1
      refute Map.has_key?(JError.to_map(error), "resolution")
      refute Map.has_key?(Jason.decode!(Jason.encode!(error)), "resolution")
    end
  end

  describe "oversized eth_getLogs contract" do
    test "preserves argument validation even when a quoted value mentions a range limit", %{
      chain: chain
    } do
      message =
        "cannot unmarshal string 'range too large' into Go value of type hexutil.Uint64"

      setup_providers([
        %{
          id: "invalid_filter",
          priority: 10,
          profile: "public",
          behavior: {:error, JError.new(-32_602, message, category: :invalid_params)}
        }
      ])

      assert {:error, error, _ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 [%{"fromBlock" => "range too large"}],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert error.category == :invalid_params
      assert error.message == message
    end

    test "tries another upstream before returning an upstream range limit", %{chain: chain} do
      setup_providers([
        %{
          id: "range_limited",
          priority: 10,
          profile: "public",
          behavior:
            {:error,
             JError.new(-32_603, "eth_getLogs range is too large, max is 1k blocks",
               category: :capability_violation
             )}
        },
        %{id: "fallback", priority: 20, profile: "public", behavior: :healthy}
      ])

      filter = %{"fromBlock" => "0x1000000", "toBlock" => "0x10007d0"}

      assert {:ok, _response, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 [filter],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert ctx.executed_channel.provider_id == "fallback"
      assert ctx.request.retries == 1
      assert length(ctx.request.attempted_channels) == 2
      assert ctx.request.budget.dispatch_count == 2
    end

    test "still falls back for a provider-specific archival limit", %{chain: chain} do
      setup_providers([
        %{
          id: "non_archival",
          priority: 10,
          profile: "public",
          behavior: {:error, JError.new(-32_000, "archive node required")}
        },
        %{id: "archival", priority: 20, profile: "public", behavior: :healthy}
      ])

      filter = %{"fromBlock" => "0x1000000", "toBlock" => "0x10007d0"}

      assert {:ok, _result, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getLogs",
                 [filter],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert ctx.request.retries == 1
      assert length(ctx.request.attempted_channels) == 2
    end
  end

  test "repeated upstream authentication failures remain visible after successful failover", %{
    chain: chain
  } do
    assert ErrorClassifier.classify(9, "Your key is deactivated").category == :auth_error

    setup_providers([
      %{
        id: "credential_deactivated",
        priority: 10,
        profile: "public",
        behavior:
          {:error,
           Lasso.JSONRPC.Error.new(9, "Your key is deactivated",
             category: :auth_error,
             retriable?: true
           )}
      },
      %{id: "healthy_fallback", priority: 20, profile: "public", behavior: :healthy}
    ])

    for _ <- 1..3 do
      assert {:ok, _result, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_blockNumber",
                 [],
                 %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
               )

      assert ctx.request.retries == 1
    end

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.any?(CredentialHealth.active("public"), fn alert ->
        alert.provider_id == "credential_deactivated" and alert.chain_count == 1 and
          alert.first_seen_ms <= alert.last_seen_ms
      end)
    end)

    assert Enum.any?(
             Lasso.Diagnostics.credential_health(),
             &(&1.provider_id == "credential_deactivated")
           )

    first_seen_ms =
      CredentialHealth.active("public")
      |> Enum.find(&(&1.provider_id == "credential_deactivated"))
      |> Map.fetch!(:first_seen_ms)

    instance_id = Catalog.lookup_instance_id("public", chain, "credential_deactivated")
    Process.sleep(5)

    CredentialHealth.observe_failure(%{
      error_category: :auth_error,
      upstream_instance_id: instance_id,
      provider_id: "credential_deactivated",
      chain_id: chain
    })

    :sys.get_state(CredentialHealth)

    assert Enum.any?(
             CredentialHealth.active("public"),
             &(&1.provider_id == "credential_deactivated" and &1.first_seen_ms == first_seen_ms)
           )

    remote_instance = "remote-#{chain}"

    remote_entry = %{
      instance_id: remote_instance,
      provider_id: "credential_deactivated",
      chain_id: chain + 1,
      profiles: ["public"],
      first_seen_ms: System.system_time(:millisecond),
      last_seen_ms: System.system_time(:millisecond),
      active?: true
    }

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "lasso:provider:credential_health",
      {:credential_health, :remote_test_node, :active, remote_entry}
    )

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.any?(
        CredentialHealth.active("public"),
        &(&1.provider_id == "credential_deactivated" and &1.chain_count == 2)
      )
    end)

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "lasso:provider:credential_health",
      {:credential_health, :remote_test_node, :resolved, remote_entry}
    )

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.any?(
        CredentialHealth.active("public"),
        &(&1.provider_id == "credential_deactivated" and &1.chain_count == 1)
      )
    end)

    CredentialHealth.observe_success(instance_id)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.all?(CredentialHealth.active("public"), &(&1.provider_id != "credential_deactivated"))
    end)
  end

  test "queued success supersedes earlier failures and the observer bounds pending work", %{
    chain: chain
  } do
    setup_providers([%{id: "queued_credential", profile: "public", behavior: :healthy}])
    instance_id = Catalog.lookup_instance_id("public", chain, "queued_credential")
    observer = Process.whereis(CredentialHealth)
    :ok = :sys.suspend(observer)
    on_exit(fn -> if Process.alive?(observer), do: :sys.resume(observer) end)

    failure = %{
      error_category: :auth_error,
      upstream_instance_id: instance_id,
      provider_id: "queued_credential",
      chain_id: chain
    }

    Enum.each(1..3, fn _ -> CredentialHealth.observe_failure(failure) end)
    Enum.each(1..1_500, fn _ -> CredentialHealth.observe_failure(failure) end)
    CredentialHealth.observe_success(instance_id)
    CredentialHealth.observe_success(instance_id)

    stats = Lasso.Diagnostics.credential_health_stats()
    assert stats.pending_failures <= 1_024
    assert stats.dropped_failures > 0
    refute Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "queued_credential"))

    :ok = :sys.resume(observer)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Lasso.Diagnostics.credential_health_stats().pending_failures == 0
    end)

    :sys.get_state(observer)
    refute Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "queued_credential"))

    expired_ms = System.system_time(:millisecond) - 11_000
    :ets.insert(:lasso_credential_health_reservations, {0, instance_id, 1, expired_ms})
    send(observer, :maintenance)
    :sys.get_state(observer)
    assert Lasso.Diagnostics.credential_health_stats().pending_failures == 0

    Enum.each(1..3, fn _ -> CredentialHealth.observe_failure(failure) end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "queued_credential"))
    end)

    :ets.insert(
      :lasso_credential_health_pending_successes,
      {instance_id, System.unique_integer([:monotonic, :positive])}
    )

    send(observer, :maintenance)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.all?(CredentialHealth.active("public"), &(&1.provider_id != "queued_credential"))
    end)
  end

  test "recovery still supersedes failures paused before reservation", %{chain: chain} do
    setup_providers([%{id: "paused_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "paused_credential")
    sequences = for _ <- 1..3, do: System.unique_integer([:monotonic, :positive])
    now_ms = System.system_time(:millisecond)
    :ets.insert(:lasso_credential_health_markers, {id, now_ms, hd(sequences)})

    CredentialHealth.observe_success(id)
    :sys.get_state(CredentialHealth)

    for {seq, slot} <- Enum.with_index(sequences) do
      :ets.insert(:lasso_credential_health_reservations, {slot, id, seq, now_ms})

      GenServer.cast(
        CredentialHealth,
        {:auth_error, id, "paused_credential", chain, ["public"], now_ms, seq, slot}
      )

      send(CredentialHealth, :maintenance)
      :sys.get_state(CredentialHealth)
    end

    state = :sys.get_state(CredentialHealth)
    refute Map.has_key?(state.instances, id)
    refute Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "paused_credential"))
  end

  test "an older delayed success preserves an active incident start", %{chain: chain} do
    setup_providers([%{id: "delayed_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "delayed_credential")
    older_success_seq = System.unique_integer([:monotonic, :positive])

    for _ <- 1..4 do
      CredentialHealth.observe_failure(%{
        error_category: :auth_error,
        upstream_instance_id: id,
        provider_id: "delayed_credential",
        chain_id: chain
      })

      Process.sleep(2)
    end

    :sys.get_state(CredentialHealth)

    first_seen_ms =
      CredentialHealth.active("public")
      |> Enum.find(&(&1.provider_id == "delayed_credential"))
      |> Map.fetch!(:first_seen_ms)

    :ets.insert(:lasso_credential_health_pending_successes, {id, older_success_seq})
    GenServer.cast(CredentialHealth, {:success, id})
    :sys.get_state(CredentialHealth)

    assert Enum.any?(
             CredentialHealth.active("public"),
             &(&1.provider_id == "delayed_credential" and &1.first_seen_ms == first_seen_ms)
           )
  end

  test "delayed recovery closes an aged incident despite a newer failure", %{chain: chain} do
    setup_providers([%{id: "aged_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "aged_credential")

    failure = %{
      error_category: :auth_error,
      upstream_instance_id: id,
      provider_id: "aged_credential",
      chain_id: chain
    }

    Enum.each(1..3, fn _ -> CredentialHealth.observe_failure(failure) end)
    :sys.get_state(CredentialHealth)
    assert Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "aged_credential"))

    success_seq = System.unique_integer([:monotonic, :positive])
    old_ms = System.system_time(:millisecond) - 121_000

    :sys.replace_state(CredentialHealth, fn state ->
      entry = Map.fetch!(state.instances, id)
      aged = %{entry | failures: Enum.map(entry.failures, fn {_ms, seq} -> {old_ms, seq} end)}
      put_in(state.instances[id], aged)
    end)

    CredentialHealth.observe_failure(failure)
    :sys.get_state(CredentialHealth)

    :ets.insert(:lasso_credential_health_pending_successes, {id, success_seq})
    GenServer.cast(CredentialHealth, {:success, id})
    :sys.get_state(CredentialHealth)

    refute Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "aged_credential"))
    assert length(:sys.get_state(CredentialHealth).instances[id].failures) == 1
  end

  test "delayed recovery splits the failures that established an incident", %{chain: chain} do
    setup_providers([%{id: "split_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "split_credential")

    failure = %{
      error_category: :auth_error,
      upstream_instance_id: id,
      provider_id: "split_credential",
      chain_id: chain
    }

    Enum.each(1..2, fn _ -> CredentialHealth.observe_failure(failure) end)
    :sys.get_state(CredentialHealth)
    success_seq = System.unique_integer([:monotonic, :positive])
    CredentialHealth.observe_failure(failure)
    :sys.get_state(CredentialHealth)
    assert Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "split_credential"))

    :ets.insert(:lasso_credential_health_pending_successes, {id, success_seq})
    GenServer.cast(CredentialHealth, {:success, id})
    :sys.get_state(CredentialHealth)

    refute Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "split_credential"))
    assert length(:sys.get_state(CredentialHealth).instances[id].failures) == 1
  end

  test "a later threshold survives delayed recovery after its evidence ages", %{chain: chain} do
    setup_providers([%{id: "later_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "later_credential")

    failure = %{
      error_category: :auth_error,
      upstream_instance_id: id,
      provider_id: "later_credential",
      chain_id: chain
    }

    CredentialHealth.observe_failure(failure)
    :sys.get_state(CredentialHealth)
    success_seq = System.unique_integer([:monotonic, :positive])
    Enum.each(1..3, fn _ -> CredentialHealth.observe_failure(failure) end)
    :sys.get_state(CredentialHealth)
    assert :sys.get_state(CredentialHealth).instances[id].active_first_seq > success_seq

    old_ms = System.system_time(:millisecond) - 121_000

    :sys.replace_state(CredentialHealth, fn state ->
      entry = Map.fetch!(state.instances, id)
      aged = %{entry | failures: Enum.map(entry.failures, fn {_ms, seq} -> {old_ms, seq} end)}
      put_in(state.instances[id], aged)
    end)

    CredentialHealth.observe_failure(failure)
    :sys.get_state(CredentialHealth)
    :ets.insert(:lasso_credential_health_pending_successes, {id, success_seq})
    GenServer.cast(CredentialHealth, {:success, id})
    :sys.get_state(CredentialHealth)

    assert Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "later_credential"))
  end

  test "equal-time failures retain the newest sequence after delayed recovery", %{chain: chain} do
    setup_providers([%{id: "tied_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "tied_credential")
    sequences = for _ <- 1..7, do: System.unique_integer([:monotonic, :positive])
    success_seq = Enum.at(sequences, 3)
    failure_sequences = Enum.take(sequences, 3) ++ Enum.drop(sequences, 4)
    occurred_ms = System.system_time(:millisecond)
    :ets.insert(:lasso_credential_health_markers, {id, occurred_ms, hd(sequences)})

    for {seq, slot} <- Enum.with_index(failure_sequences) do
      :ets.insert(:lasso_credential_health_reservations, {slot, id, seq, occurred_ms})

      GenServer.cast(
        CredentialHealth,
        {:auth_error, id, "tied_credential", chain, ["public"], occurred_ms, seq, slot}
      )
    end

    :sys.get_state(CredentialHealth)
    :ets.insert(:lasso_credential_health_pending_successes, {id, success_seq})
    GenServer.cast(CredentialHealth, {:success, id})
    :sys.get_state(CredentialHealth)

    assert Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "tied_credential"))
  end

  test "active credential incidents follow current profile membership", %{chain: chain} do
    setup_providers([%{id: "moving_credential", profile: "public", behavior: :healthy}])
    id = Catalog.lookup_instance_id("public", chain, "moving_credential")

    failure = %{
      error_category: :auth_error,
      upstream_instance_id: id,
      provider_id: "moving_credential",
      chain_id: chain
    }

    Enum.each(1..3, fn _ -> CredentialHealth.observe_failure(failure) end)
    :sys.get_state(CredentialHealth)
    assert Enum.any?(CredentialHealth.active("public"), &(&1.provider_id == "moving_credential"))

    key = {Catalog.publication(), :catalog, {:instance_refs, id}}
    [{^key, refs}] = :ets.lookup(:lasso_fleet_views, key)

    try do
      :ets.insert(:lasso_fleet_views, {key, ["premium"]})

      CredentialHealth.observe_failure(failure)
      :sys.get_state(CredentialHealth)

      assert Enum.any?(
               CredentialHealth.active("premium"),
               &(&1.provider_id == "moving_credential")
             )

      refute Enum.any?(
               CredentialHealth.active("public"),
               &(&1.provider_id == "moving_credential")
             )

      :ets.insert(:lasso_fleet_views, {key, []})

      send(CredentialHealth, :heartbeat)
      :sys.get_state(CredentialHealth)
      refute Enum.any?(CredentialHealth.active(), &(&1.provider_id == "moving_credential"))
    after
      :ets.insert(:lasso_fleet_views, {key, refs})
    end
  end

  describe "circuit breaker coordination" do
    test "fails over when circuit breaker is open", %{chain: chain} do
      hold_open_cooldown()
      profile = "public"

      # Setup primary and backup providers
      setup_providers([
        %{id: "primary", priority: 10, behavior: :healthy, profile: profile},
        %{id: "backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      # Ensure circuit breakers exist before forcing open
      CircuitBreakerHelper.ensure_circuit_breaker_started("#{chain}:primary", :http)

      # Manually open circuit breaker on primary
      CircuitBreakerHelper.force_open({"#{chain}:primary", :http})

      # Give circuit breaker a moment to process the open command
      Process.sleep(100)

      # Verify circuit breaker is open
      CircuitBreakerHelper.assert_circuit_breaker_state({"#{chain}:primary", :http}, :open)

      # Execute request - should automatically use backup
      {:ok, result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      # Verify request succeeded (using backup)
      assert %Response.Success{} = result
      # eth_blockNumber returns a hex string in raw_bytes
      {:ok, block_number} = Response.Success.decode_result(result)
      assert String.starts_with?(block_number, "0x")
    end

    test "opens circuit breaker after repeated failures", %{chain: chain} do
      hold_open_cooldown()
      profile = "public"

      # Setup provider that always fails
      setup_providers([
        %{id: "failing_provider", priority: 10, behavior: :always_fail, profile: profile}
      ])

      # Execute multiple requests to trigger circuit breaker
      # Circuit breaker typically opens after 3-5 failures
      for _ <- 1..5 do
        {:error, _reason, _ctx} =
          RequestPipeline.execute_via_channels(
            chain,
            "eth_blockNumber",
            [],
            %RequestOptions{
              strategy: :load_balanced,
              timeout_ms: 30_000,
              provider_override: "failing_provider"
            }
          )

        # Small delay between attempts
        Process.sleep(10)
      end

      # Give circuit breaker time to open
      Process.sleep(500)

      # Verify circuit breaker is now open
      instance_id = Lasso.Providers.Catalog.lookup_instance_id(profile, chain, "failing_provider")
      CircuitBreakerHelper.assert_circuit_breaker_state({instance_id, :http}, :open)

      # Next request should fail immediately with :circuit_open
      {:error, error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "failing_provider",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      assert %Lasso.JSONRPC.Error{} = error
      assert error.code == -32_000
      assert error.category in [:provider_error, :circuit_breaker_open, :unknown]
    end

    test "circuit breaker respects recovery timeout", %{chain: chain} do
      hold_open_cooldown()
      profile = "public"

      # Setup provider with intermittent failures
      setup_providers([
        %{
          id: "flaky",
          priority: 10,
          behavior: MockProviderBehavior.intermittent_failures(0.0),
          profile: profile
        }
      ])

      # Attach telemetry collector BEFORE forcing circuit breaker open
      {:ok, open_collector} =
        Lasso.Testing.TelemetrySync.attach_collector([:lasso, :circuit_breaker, :open])

      # Force circuit breaker open
      instance_id = Lasso.Providers.Catalog.lookup_instance_id(profile, chain, "flaky")
      CircuitBreakerHelper.force_open({instance_id, :http})

      # Wait for telemetry event
      {:ok, _measurements, _metadata} =
        Lasso.Testing.TelemetrySync.await_event(open_collector, timeout: 2000)

      # Immediate request should fail with circuit open
      {:error, _, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "flaky",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      # Wait for circuit breaker recovery timeout (typically 60s in tests)
      # For testing, we can manually close it
      Process.sleep(100)

      # Attach telemetry collector BEFORE forcing circuit breaker closed
      {:ok, close_collector} =
        Lasso.Testing.TelemetrySync.attach_collector([:lasso, :circuit_breaker, :close])

      CircuitBreakerHelper.reset_to_closed({instance_id, :http})

      # Wait for telemetry event
      {:ok, _measurements, _metadata} =
        Lasso.Testing.TelemetrySync.await_event(close_collector, timeout: 2000)

      # Now requests should work again
      # (fails because behavior is 0% success, but circuit is closed)
      result =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "flaky",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      # Should get an actual provider result, not a circuit breaker rejection.
      assert {_status, value, _ctx} = result
      refute match?(%Lasso.JSONRPC.Error{category: :circuit_breaker_open}, value)
    end
  end

  describe "provider selection and failover" do
    test "selects provider based on priority", %{chain: chain} do
      profile = "public"

      # Setup providers with different priorities
      setup_providers([
        %{id: "low_priority", priority: 100, behavior: :healthy, profile: profile},
        %{id: "high_priority", priority: 10, behavior: :healthy, profile: profile}
      ])

      {:ok, _result, ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      assert ctx.executed_channel.provider_id == "high_priority"
    end

    test "fails over to backup provider on retriable error", %{chain: chain} do
      profile = "public"

      # Setup primary that fails, backup that succeeds
      setup_providers([
        %{id: "primary", priority: 10, behavior: :always_fail, profile: profile},
        %{id: "backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      # Execute request - should failover to backup
      {:ok, result, ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      # Request should succeed via backup - now returns Response.Success
      assert %Response.Success{} = result
      {:ok, block_number} = Response.Success.decode_result(result)
      assert String.starts_with?(block_number, "0x")
      assert ctx.executed_channel.provider_id == "backup"

      assert Enum.map(ctx.request.attempted_channels, & &1.channel.provider_id) == [
               "primary",
               "backup"
             ]
    end

    test "fastest preserves ranked fallback and full candidate metadata", %{chain: chain} do
      profile = "public"

      setup_providers([
        %{
          id: "a_failing",
          priority: 10,
          behavior: MockProviderBehavior.method_specific(%{"eth_getBalance" => :always_fail}),
          profile: profile
        },
        %{id: "z_backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      record_success_latency(profile, chain, "a_failing", 1_000)
      record_success_latency(profile, chain, "z_backup", 1_000_000)

      assert {:ok, %Response.Success{}, ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_getBalance",
                 ["0x0000000000000000000000000000000000000000", "latest"],
                 %RequestOptions{strategy: :fastest, timeout_ms: 30_000}
               )

      assert ctx.executed_channel.provider_id == "z_backup"

      assert Enum.map(ctx.request.attempted_channels, & &1.channel.provider_id) == [
               "a_failing",
               "z_backup"
             ]

      assert ctx.candidate_providers == ["a_failing:http", "z_backup:http"]
    end

    test "respects provider override without failover", %{chain: chain} do
      profile = "public"

      # Setup two providers
      setup_providers([
        %{id: "primary", priority: 10, behavior: :healthy, profile: profile},
        %{id: "backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      # Execute with override and no failover
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "backup",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      # Should succeed using backup
      # (If it failed, would not failover to primary)
    end

    test "provider override with failover allows retry", %{chain: chain} do
      profile = "public"

      # Setup override provider that fails, and backup
      setup_providers([
        %{id: "preferred", priority: 50, behavior: :always_fail, profile: profile},
        %{id: "fallback", priority: 100, behavior: :healthy, profile: profile}
      ])

      # Execute with override and failover enabled
      {:ok, result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "preferred",
            failover_on_override: true,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      # Should succeed by failing over from preferred to fallback - now returns Response.Success
      assert %Response.Success{} = result
      {:ok, block_number} = Response.Success.decode_result(result)
      assert String.starts_with?(block_number, "0x")
    end
  end

  describe "adapter validation and parameter handling" do
    test "object and array log filters skip a provider whose block-range limit they exceed", %{
      chain: chain
    } do
      caller = self()

      setup_providers([
        %{
          id: "bounded-logs",
          profile: "public",
          capabilities: %{limits: %{max_block_range: 10}},
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(caller, {:bounded_request, method, params})
               {:ok, []}
             end}
        },
        %{
          id: "unbounded-logs",
          profile: "public",
          behavior:
            {:conditional,
             fn method, params, _state ->
               send(caller, {:unbounded_request, method, params})
               {:ok, []}
             end}
        }
      ])

      filter = %{"fromBlock" => "0x1", "toBlock" => "0x20"}

      for params <- [filter, [filter]] do
        assert {:ok, %Response.Success{}, _ctx} =
                 RequestPipeline.execute_via_channels(
                   chain,
                   "eth_getLogs",
                   params,
                   %RequestOptions{
                     profile: "public",
                     provider_override: "bounded-logs",
                     failover_on_override: true,
                     strategy: :priority,
                     timeout_ms: 5_000
                   }
                 )

        assert_receive {:unbounded_request, "eth_getLogs", ^params}
        refute_received {:bounded_request, "eth_getLogs", _}
      end
    end

    test "skips providers that reject parameters", %{chain: chain} do
      profile = "public"

      # This test would require a method that some providers don't support
      # For now, we test with a generic method that all providers accept
      setup_providers([
        %{id: "provider1", priority: 10, behavior: :healthy, profile: profile},
        %{id: "provider2", priority: 20, behavior: :healthy, profile: profile}
      ])

      # Execute standard method - should work on any provider
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :load_balanced, timeout_ms: 30_000}
        )

      # In a real scenario with provider-specific adapter logic:
      # - Provider1 might reject "debug_traceTransaction"
      # - Pipeline would skip to Provider2
      # - Request would succeed on Provider2
    end

    test "handles empty parameters correctly", %{chain: chain} do
      profile = "public"

      setup_providers([
        %{id: "provider", priority: 10, behavior: :healthy, profile: profile}
      ])

      # Execute with empty params
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :load_balanced, timeout_ms: 30_000}
        )

      # Execute with nil params
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          nil,
          %RequestOptions{strategy: :load_balanced, timeout_ms: 30_000}
        )

      # Both should succeed
    end
  end

  describe "error handling and classification" do
    test "classifies errors correctly", %{chain: chain} do
      profile = "public"

      # Setup provider with specific error behavior
      setup_providers([
        %{
          id: "provider",
          priority: 10,
          behavior: {:error, %{code: -32_000, message: "Server error"}},
          profile: profile
        }
      ])

      # Execute request
      {:error, error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "provider",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      assert %Lasso.JSONRPC.Error{} = error
      assert is_atom(error.category)
      assert is_integer(error.code)
    end

    test "handles timeout errors", %{chain: chain} do
      profile = "public"

      # Setup provider that times out
      setup_providers([
        %{id: "slow", priority: 10, behavior: :always_timeout, profile: profile}
      ])

      # Execute with short timeout
      start_time = System.monotonic_time(:millisecond)

      {:error, _error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "slow",
            failover_on_override: false,
            timeout_ms: 100,
            strategy: :load_balanced
          }
        )

      duration = System.monotonic_time(:millisecond) - start_time

      # Should timeout quickly (within tolerance)
      assert duration < 500
    end

    test "returns provider_not_found when override targets unknown provider", %{chain: chain} do
      profile = "public"

      setup_providers([
        %{id: "real_provider", priority: 10, behavior: :healthy, profile: profile}
      ])

      {:error, error, ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "ghost_provider",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced
          }
        )

      assert %Lasso.JSONRPC.Error{} = error
      assert error.code == -32_602
      assert error.category == :invalid_params
      assert error.retriable? == false
      assert error.message =~ "ghost_provider"
      assert error.data.provider_id == "ghost_provider"
      assert error.data.chain_id == chain
      assert ctx.executed_channel == nil
    end
  end

  describe "transport selection" do
    test "respects transport override", %{chain: chain} do
      profile = "public"

      # Setup providers on multiple transports
      setup_providers([
        %{id: "provider", priority: 10, behavior: :healthy, profile: profile}
      ])

      # Execute with HTTP transport override
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{transport: :http, timeout_ms: 30_000, strategy: :load_balanced}
        )

      # Execute with WS transport override (if supported)
      # {:ok, _result} = RequestPipeline.execute_via_channels(
      #   chain,
      #   "eth_blockNumber",
      #   [],
      #   transport_override: :ws
      # )
    end
  end

  describe "bounded request diagnostics" do
    test "canonical request projection reaches the dashboard event stream", %{chain: chain} do
      profile = "public"
      request_id = "dashboard-routing-#{System.unique_integer([:positive])}"

      setup_providers([
        %{id: "dashboard-route", priority: 10, behavior: :healthy, profile: profile}
      ])

      :ok = EventStream.subscribe(profile)
      on_exit(fn -> EventStream.unsubscribe(profile) end)
      assert_receive {:dashboard_snapshot, _snapshot}, 1_000
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.routing_decision(profile))

      assert {:ok, _result, _ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_blockNumber",
                 [],
                 %RequestOptions{
                   strategy: :load_balanced,
                   timeout_ms: 30_000,
                   request_id: request_id
                 }
               )

      assert_receive %RoutingDecision{request_id: ^request_id}, 1_000

      assert %{
               request_id: ^request_id,
               chain_id: ^chain,
               method: "eth_blockNumber",
               provider_id: "dashboard-route",
               instance_id: instance_id,
               transport: :http,
               request_origin: :client,
               result: :success,
               failover_count: 0
             } = await_dashboard_routing_event(request_id)

      assert is_binary(instance_id)
    end

    test "fallback publishes only the final routed request decision", %{chain: chain} do
      profile = "public"
      request_id = "dashboard-fallback-#{System.unique_integer([:positive])}"

      setup_providers([
        %{id: "dashboard-failing", priority: 10, behavior: :always_fail, profile: profile},
        %{id: "dashboard-backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      topic = Lasso.Topics.routing_decision(profile)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

      assert {:ok, _result, _ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_blockNumber",
                 [],
                 %RequestOptions{
                   strategy: :priority,
                   timeout_ms: 30_000,
                   request_id: request_id
                 }
               )

      assert_receive %RoutingDecision{
                       request_id: ^request_id,
                       provider_id: "dashboard-backup",
                       result: :success,
                       failover_count: 1
                     },
                     1_000

      refute_receive %RoutingDecision{request_id: ^request_id}, 100
    end

    test "terminal upstream errors publish one truthful routed decision", %{chain: chain} do
      profile = "public"
      request_id = "dashboard-error-#{System.unique_integer([:positive])}"

      setup_providers([
        %{id: "dashboard-error", priority: 10, behavior: :always_fail, profile: profile}
      ])

      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.routing_decision(profile))

      assert {:error, _error, _ctx} =
               RequestPipeline.execute_via_channels(
                 chain,
                 "eth_blockNumber",
                 [],
                 %RequestOptions{
                   provider_override: "dashboard-error",
                   failover_on_override: false,
                   strategy: :load_balanced,
                   timeout_ms: 30_000,
                   request_id: request_id
                 }
               )

      assert_receive %RoutingDecision{
                       request_id: ^request_id,
                       provider_id: "dashboard-error",
                       result: :error,
                       failover_count: 0
                     },
                     1_000

      refute_receive %RoutingDecision{request_id: ^request_id}, 100
    end

    test "blocking telemetry cannot delay the request response", %{chain: chain} do
      profile = "public"
      request_id = "blocked-terminal-sink-#{System.unique_integer([:positive])}"

      setup_providers([
        %{id: "sink-isolated", priority: 10, behavior: :healthy, profile: profile}
      ])

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:lasso, :rpc, :request, :terminal],
          fn _event, _measurements, metadata, _config ->
            if metadata.request_id == request_id do
              send(test_pid, {:terminal_sink_blocked, self()})
              receive do: (:release_terminal_sink -> :ok)
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      request =
        Task.async(fn ->
          RequestPipeline.execute_via_channels(
            chain,
            "eth_blockNumber",
            [],
            %RequestOptions{
              strategy: :load_balanced,
              timeout_ms: 30_000,
              request_id: request_id
            }
          )
        end)

      assert_receive {:terminal_sink_blocked, sink_pid}, 1_000
      assert {:ok, _result, _ctx} = Task.await(request, 1_000)
      send(sink_pid, :release_terminal_sink)
    end

    test "emits one asynchronous request terminal", %{chain: chain} do
      profile = "public"
      request_id = "request-terminal-once"

      setup_providers([
        %{id: "provider", priority: 10, behavior: :healthy, profile: profile}
      ])

      {:ok, collector} =
        Lasso.Testing.TelemetrySync.attach_collector(
          [:lasso, :rpc, :request, :terminal],
          match: [request_id: request_id]
        )

      # Execute request
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            strategy: :load_balanced,
            timeout_ms: 30_000,
            request_id: request_id
          }
        )

      {:ok, measurements, metadata} =
        Lasso.Testing.TelemetrySync.await_event(collector, timeout: 2_000)

      assert measurements.count == 1
      assert measurements.elapsed_us >= 0
      assert metadata.chain_id == chain
      assert metadata.diagnostic == :request_returned
      assert metadata.dispatch_count == 1
    end

    test "classifies successful request terminals", %{chain: chain} do
      profile = "public"
      request_id = "successful-request-terminal"

      setup_providers([
        %{id: "provider", priority: 10, behavior: :healthy, profile: profile}
      ])

      {:ok, collector} =
        Lasso.Testing.TelemetrySync.attach_collector(
          [:lasso, :rpc, :request, :terminal],
          match: [request_id: request_id]
        )

      # Execute request
      {:ok, _result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            strategy: :load_balanced,
            timeout_ms: 30_000,
            request_id: request_id
          }
        )

      {:ok, measurements, metadata} =
        Lasso.Testing.TelemetrySync.await_event(collector, timeout: 2000)

      assert measurements.elapsed_us >= 0
      assert metadata.diagnostic == :request_returned
    end

    test "classifies failed request terminals", %{chain: chain} do
      profile = "public"
      request_id = "failed-request-terminal"

      setup_providers([
        %{id: "failing", priority: 10, behavior: :always_fail, profile: profile}
      ])

      {:ok, collector} =
        Lasso.Testing.TelemetrySync.attach_collector(
          [:lasso, :rpc, :request, :terminal],
          match: [request_id: request_id]
        )

      # Execute request that will fail
      {:error, _, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "failing",
            failover_on_override: false,
            timeout_ms: 30_000,
            strategy: :load_balanced,
            request_id: request_id
          }
        )

      {:ok, measurements, metadata} =
        Lasso.Testing.TelemetrySync.await_event(collector, timeout: 2000)

      assert measurements.elapsed_us >= 0
      assert metadata.diagnostic == :request_returned
    end
  end

  describe "retry and resilience" do
    test "gives up after max retries", %{chain: chain} do
      profile = "public"
      request_id = "request-retries-exhausted"

      # Setup only failing providers
      setup_providers([
        %{id: "fail1", priority: 10, behavior: :always_fail, profile: profile},
        %{id: "fail2", priority: 20, behavior: :always_fail, profile: profile}
      ])

      {:ok, collector} =
        Lasso.Testing.TelemetrySync.attach_collector(
          [:lasso, :rpc, :request, :terminal],
          match: [request_id: request_id]
        )

      # Execute request
      {:error, _error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            strategy: :load_balanced,
            timeout_ms: 30_000,
            request_id: request_id
          }
        )

      {:ok, _measurements, metadata} =
        Lasso.Testing.TelemetrySync.await_event(collector, timeout: 2000)

      assert metadata.diagnostic == :request_returned
      assert metadata.dispatch_count == 2
    end
  end

  describe "rate limit failover" do
    test "rate-limited provider triggers automatic failover to healthy provider", %{chain: chain} do
      profile = "public"

      rate_limit_error =
        %Lasso.JSONRPC.Error{
          code: 429,
          message: "Rate limit exceeded",
          category: :rate_limit,
          retriable?: true
        }

      setup_providers([
        %{
          id: "rate_limited",
          priority: 10,
          behavior: {:error, rate_limit_error},
          profile: profile
        },
        %{id: "healthy_backup", priority: 20, behavior: :healthy, profile: profile}
      ])

      CircuitBreakerHelper.ensure_circuit_breaker_started("#{chain}:rate_limited", :http)
      CircuitBreakerHelper.ensure_circuit_breaker_started("#{chain}:healthy_backup", :http)

      # Request should failover to healthy backup via normal retry logic
      {:ok, result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      assert %Response.Success{} = result
      {:ok, block_number} = Response.Success.decode_result(result)
      assert String.starts_with?(block_number, "0x")

      # Send rate limit errors directly to the rate-limited provider
      for _ <- 1..2 do
        {:error, _, _} =
          RequestPipeline.execute_via_channels(
            chain,
            "eth_blockNumber",
            [],
            %RequestOptions{
              provider_override: "rate_limited",
              failover_on_override: false,
              timeout_ms: 30_000
            }
          )

        Process.sleep(100)
      end

      Process.sleep(500)

      # Rate limits are handled by RateLimitState tiering, not circuit breakers
      breaker_id = {"#{chain}:rate_limited", :http}
      CircuitBreakerHelper.assert_circuit_breaker_state(breaker_id, :closed)

      # Subsequent requests still succeed via failover
      {:ok, result2, _ctx2} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      assert %Response.Success{} = result2
    end

    test "rate limit errors do not open circuit breaker (handled by RateLimitState tiering)", %{
      chain: chain
    } do
      profile = "public"

      rate_limit_error =
        %Lasso.JSONRPC.Error{
          code: 429,
          message: "Rate limit exceeded",
          category: :rate_limit,
          retriable?: true
        }

      setup_providers([
        %{
          id: "rate_limited_fast",
          priority: 10,
          behavior: {:error, rate_limit_error},
          profile: profile
        }
      ])

      CircuitBreakerHelper.ensure_circuit_breaker_started("#{chain}:rate_limited_fast", :http)

      for _ <- 1..2 do
        {:error, _error, _ctx} =
          RequestPipeline.execute_via_channels(
            chain,
            "eth_blockNumber",
            [],
            %RequestOptions{
              provider_override: "rate_limited_fast",
              failover_on_override: false,
              timeout_ms: 30_000
            }
          )

        Process.sleep(50)
      end

      Process.sleep(500)

      # Circuit should remain closed — rate limits don't trip circuit breakers
      CircuitBreakerHelper.assert_circuit_breaker_state(
        {"#{chain}:rate_limited_fast", :http},
        :closed
      )
    end

    test "multiple providers can be rate-limited independently without opening circuits", %{
      chain: chain
    } do
      profile = "public"

      rate_limit_error =
        %Lasso.JSONRPC.Error{
          code: 429,
          message: "Rate limit exceeded",
          category: :rate_limit,
          retriable?: true
        }

      setup_providers([
        %{id: "provider_a", priority: 10, behavior: {:error, rate_limit_error}, profile: profile},
        %{id: "provider_b", priority: 20, behavior: {:error, rate_limit_error}, profile: profile},
        %{id: "provider_c", priority: 30, behavior: :healthy, profile: profile}
      ])

      for provider_id <- ["provider_a", "provider_b", "provider_c"] do
        CircuitBreakerHelper.ensure_circuit_breaker_started("#{chain}:#{provider_id}", :http)
      end

      # Rate limit provider_a
      for _ <- 1..2 do
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "provider_a",
            failover_on_override: false,
            timeout_ms: 30_000
          }
        )

        Process.sleep(50)
      end

      Process.sleep(300)

      # Rate limit provider_b
      for _ <- 1..2 do
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            provider_override: "provider_b",
            failover_on_override: false,
            timeout_ms: 30_000
          }
        )

        Process.sleep(50)
      end

      Process.sleep(300)

      # All circuits remain closed — rate limits are handled by RateLimitState tiering
      CircuitBreakerHelper.assert_circuit_breaker_state(
        {"#{chain}:provider_a", :http},
        :closed
      )

      CircuitBreakerHelper.assert_circuit_breaker_state(
        {"#{chain}:provider_b", :http},
        :closed
      )

      CircuitBreakerHelper.assert_circuit_breaker_state(
        {"#{chain}:provider_c", :http},
        :closed
      )

      # Request with priority strategy should still succeed via failover
      {:ok, result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{strategy: :priority, timeout_ms: 30_000}
        )

      assert %Response.Success{} = result
    end
  end

  describe "shared circuit breaker profile behavior" do
    test "timeout-heavy traffic in one profile does not open shared circuit for another profile",
         %{
           chain: chain
         } do
      primary_profile = "public"
      secondary_profile = "testnet"
      provider_id = "shared_timeout"

      timeout_error =
        %Lasso.JSONRPC.Error{
          code: -32_007,
          message: "Request timeout",
          category: :timeout,
          retriable?: true,
          breaker_penalty?: true
        }

      setup_providers([
        %{id: provider_id, priority: 10, behavior: :healthy, profile: primary_profile}
      ])

      register_shared_profile_provider(chain, secondary_profile, provider_id, priority: 10)

      instance_primary =
        Lasso.Providers.Catalog.lookup_instance_id(primary_profile, chain, provider_id)

      instance_secondary =
        Lasso.Providers.Catalog.lookup_instance_id(secondary_profile, chain, provider_id)

      assert is_binary(instance_primary)
      assert instance_primary == instance_secondary

      CircuitBreakerHelper.ensure_circuit_breaker_started(instance_primary, :http)

      set_shared_breaker_mode(instance_primary, :http,
        timeout: 1,
        network_error: 1,
        server_error: 1
      )

      for _ <- 1..3 do
        assert {:executed, {:error, _}} =
                 Lasso.Core.Support.CircuitBreaker.call(
                   {instance_primary, :http},
                   fn -> {:error, timeout_error} end
                 )
      end

      Process.sleep(50)
      CircuitBreakerHelper.assert_circuit_breaker_state({instance_primary, :http}, :closed)

      {:ok, result, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            profile: secondary_profile,
            provider_override: provider_id,
            failover_on_override: false,
            timeout_ms: 1_000,
            strategy: :load_balanced
          }
        )

      assert %Response.Success{} = result
      CircuitBreakerHelper.assert_circuit_breaker_state({instance_primary, :http}, :closed)
    end

    test "server/network style failures in one profile open shared circuit for the shared instance",
         %{
           chain: chain
         } do
      hold_open_cooldown()
      primary_profile = "public"
      secondary_profile = "testnet"
      provider_id = "shared_network"

      network_error =
        %Lasso.JSONRPC.Error{
          code: -32_002,
          message: "Upstream service unavailable",
          category: :server_error,
          retriable?: true,
          breaker_penalty?: false
        }

      delayed_network_failure =
        MockProviderBehavior.parameter_sensitive(fn _method, _params, _state ->
          Process.sleep(300)
          {:error, network_error}
        end)

      setup_providers([
        %{
          id: provider_id,
          priority: 10,
          behavior: delayed_network_failure,
          profile: primary_profile
        }
      ])

      register_shared_profile_provider(chain, secondary_profile, provider_id, priority: 10)

      instance_primary =
        Lasso.Providers.Catalog.lookup_instance_id(primary_profile, chain, provider_id)

      instance_secondary =
        Lasso.Providers.Catalog.lookup_instance_id(secondary_profile, chain, provider_id)

      assert is_binary(instance_primary)
      assert instance_primary == instance_secondary

      CircuitBreakerHelper.ensure_circuit_breaker_started(instance_primary, :http)

      set_shared_breaker_mode(instance_primary, :http,
        timeout: 1,
        network_error: 1,
        server_error: 1
      )

      {:error, _error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            profile: primary_profile,
            provider_override: provider_id,
            failover_on_override: false,
            timeout_ms: 1_000,
            strategy: :load_balanced
          }
        )

      Process.sleep(100)
      CircuitBreakerHelper.assert_circuit_breaker_state({instance_primary, :http}, :open)

      start_ms = System.monotonic_time(:millisecond)

      {:error, _error, _ctx} =
        RequestPipeline.execute_via_channels(
          chain,
          "eth_blockNumber",
          [],
          %RequestOptions{
            profile: secondary_profile,
            provider_override: provider_id,
            failover_on_override: false,
            timeout_ms: 1_000,
            strategy: :load_balanced
          }
        )

      elapsed_ms = System.monotonic_time(:millisecond) - start_ms
      assert elapsed_ms < 150
    end
  end

  defp set_shared_breaker_mode(instance_id, transport, category_thresholds) do
    via = Lasso.Core.Support.CircuitBreaker.via_name({instance_id, transport})
    pid = GenServer.whereis(via)
    assert is_pid(pid)

    :sys.replace_state(pid, fn state ->
      updated_thresholds = Map.merge(state.category_thresholds, Map.new(category_thresholds))

      %{
        state
        | shared_mode: true,
          category_thresholds: updated_thresholds
      }
    end)
  end

  defp record_success_latency(profile, chain, provider_id, duration_us) do
    instance_id = Catalog.lookup_instance_id(profile, chain, provider_id)
    generation = Catalog.active_generation()
    now_us = System.monotonic_time(:microsecond)

    Enum.each(0..2, fn offset ->
      identity =
        AttemptIdentity.new(
          request_id: "fastest-fallback-request",
          attempt_id: "fastest-fallback-#{provider_id}-#{offset}",
          profile: profile,
          chain_id: chain,
          upstream_instance_id: instance_id,
          transport: :http,
          route_generation: generation,
          circuit_scope: :broad,
          circuit_epoch: 1,
          execution_safety: :replay_safe,
          routing_intent: "fastest",
          workload_key: "client_state",
          request_budget_ms: 100,
          candidate_admission_count: 1,
          dispatch_count: 1
        )

      fact = AttemptTerminal.Response.new(identity, :success, duration_us)

      assert :ok =
               AttemptProjection.apply_control(%{
                 AttemptProjection.new(fact, provider_id, "eth_getBalance")
                 | emitted_at_us: now_us + offset
               })
    end)
  end

  defp register_shared_profile_provider(chain, profile, provider_id, opts) do
    priority = Keyword.get(opts, :priority, 10)

    provider_config = %{
      id: provider_id,
      name: "Mock HTTP Provider #{provider_id}",
      url: "http://mock-#{provider_id}.test",
      type: "test",
      priority: priority,
      archival: true,
      __mock__: true
    }

    :ok = Lasso.Testing.ChainHelper.ensure_chain_exists(chain, profile: profile)
    :ok = Lasso.Config.ConfigStore.register_provider_runtime(profile, chain, provider_config)
    Lasso.Providers.Catalog.build_from_config()

    :ok =
      Lasso.RPC.TransportRegistry.initialize_provider_channels(
        profile,
        chain,
        provider_id,
        provider_config
      )

    ExUnit.Callbacks.on_exit(
      {:cleanup_shared_profile_provider, profile, chain, provider_id},
      fn ->
        Lasso.Config.ConfigStore.unregister_provider_runtime(profile, chain, provider_id)
        Lasso.Providers.Catalog.build_from_config()
      end
    )
  end

  defp await_dashboard_routing_event(request_id, deadline_ms \\ nil) do
    deadline_ms = deadline_ms || System.monotonic_time(:millisecond) + 2_000
    remaining_ms = max(deadline_ms - System.monotonic_time(:millisecond), 0)

    receive do
      {:dashboard_batch, %{routing_events: events}} ->
        case Enum.find(events, &(Map.get(&1, :request_id) == request_id)) do
          nil -> await_dashboard_routing_event(request_id, deadline_ms)
          event -> event
        end
    after
      remaining_ms -> flunk("dashboard did not receive routing event #{request_id}")
    end
  end

  test "a handler shut down mid-request records caller abandonment and returns", %{chain: chain} do
    RequestTerminals.trace()

    setup_providers([
      %{
        id: "slow_upstream",
        profile: "public",
        background_observations: false,
        behavior:
          {:conditional,
           fn _method, _params, _state ->
             Process.sleep(3_000)
             {:ok, "0x1"}
           end}
      }
    ])

    test_pid = self()

    # Stands in for Cowboy's connection process, which stops a request handler
    # with exit(handler, :shutdown) when the client connection closes.
    connection =
      spawn(fn ->
        handler =
          spawn_link(fn ->
            result =
              RequestPipeline.execute_via_channels(chain, "eth_blockNumber", [], %RequestOptions{
                profile: "public",
                strategy: :priority,
                timeout_ms: 5_000
              })

            send(test_pid, {:handler_result, result})
          end)

        send(test_pid, {:handler, handler})
        Process.sleep(:infinity)
      end)

    assert_receive {:handler, handler}, 1_000
    handler_monitor = Process.monitor(handler)
    Process.sleep(300)
    Process.exit(handler, :shutdown)

    assert_receive {:handler_result, {:error, error, ctx}}, 2_000
    assert error.category == :cancelled

    assert %Lasso.RPC.AttemptTerminal.Cancelled{reason: :owner_shutdown} =
             ctx.terminal_attempt_fact

    assert %Lasso.RPC.RequestTerminal.CallerAbandonment{} =
             RequestTerminals.recorded(ctx)

    assert_receive {:DOWN, ^handler_monitor, :process, ^handler, :normal}, 1_000
    Process.exit(connection, :kill)
  end

  test "a handler shut down while a read races its hedge records caller abandonment and returns",
       %{chain: chain} do
    RequestTerminals.trace()
    test_pid = self()

    slow = fn id ->
      %{
        id: id,
        profile: "public",
        priority: if(id == "racing_first", do: 10, else: 20),
        background_observations: false,
        behavior:
          {:conditional,
           fn _method, _params, _state ->
             send(test_pid, {:upstream_call, id})
             Process.sleep(3_000)
             {:ok, "0x1"}
           end}
      }
    end

    setup_providers([slow.("racing_first"), slow.("racing_second")])

    connection =
      spawn(fn ->
        handler =
          spawn_link(fn ->
            result =
              RequestPipeline.execute_via_channels(
                chain,
                "eth_getBalance",
                ["0x0000000000000000000000000000000000000001", "latest"],
                %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
              )

            send(test_pid, {:handler_result, result})
          end)

        send(test_pid, {:handler, handler})
        Process.sleep(:infinity)
      end)

    assert_receive {:handler, handler}, 1_000
    handler_monitor = Process.monitor(handler)
    assert_receive {:upstream_call, "racing_first"}, 1_000
    assert_receive {:upstream_call, "racing_second"}, 1_000
    Process.exit(handler, :shutdown)

    assert_receive {:handler_result, {:error, error, ctx}}, 2_000
    assert error.category == :cancelled

    assert [:owner_shutdown, :owner_shutdown] =
             Enum.map(ctx.request.attempted_channels, & &1.outcome)

    assert %Lasso.RPC.RequestTerminal.CallerAbandonment{} = RequestTerminals.recorded(ctx)
    assert_receive {:DOWN, ^handler_monitor, :process, ^handler, :normal}, 1_000
    Process.exit(connection, :kill)
  end

  describe "request terminal" do
    setup do: RequestTerminals.trace()

    test "a stale quota response cannot become the terminal after a later admission rejection",
         %{chain: chain} do
      setup_providers([
        %{id: "quota", priority: 10, behavior: {:error, JError.new(-32_005, "rate limited")}},
        %{id: "rejected", priority: 20, behavior: :healthy}
      ])

      id = Catalog.lookup_instance_id("public", chain, "rejected")
      ChainIdentity.record(ChainIdentity.capture(id, Catalog.snapshot()), :rejected)

      assert {:error, _error, ctx} = terminal_request(chain, "eth_blockNumber", [])
      assert %AttemptTerminal.Response{error_category: :quota} = ctx.terminal_attempt_fact

      assert %RequestTerminal.OrdinaryExhaustion{
               reason: :admission_unavailable,
               candidate_admission_count: 2,
               dispatch_count: 1
             } = RequestTerminals.recorded(ctx)
    end

    test "a prior provider failure cannot override later ordinary exhaustion", %{chain: chain} do
      setup_providers([
        %{id: "failing", priority: 10, behavior: :always_fail},
        %{
          id: "bounded",
          priority: 20,
          behavior: :healthy,
          capabilities: %{limits: %{max_block_range: 10}}
        }
      ])

      filter = %{"fromBlock" => "0x1", "toBlock" => "0x20"}
      assert {:error, _error, ctx} = terminal_request(chain, "eth_getLogs", [filter])

      assert %AttemptTerminal.Response{error_category: :provider_failure} =
               ctx.terminal_attempt_fact

      assert %RequestTerminal.OrdinaryExhaustion{
               reason: :providers_exhausted,
               candidate_admission_count: 2,
               dispatch_count: 1
             } = RequestTerminals.recorded(ctx)
    end

    test "only the response returned to the client is embedded", %{chain: chain} do
      setup_providers([
        %{id: "failing", priority: 10, behavior: :always_fail},
        %{id: "serving", priority: 20, behavior: :healthy}
      ])

      assert {:ok, _response, ctx} = terminal_request(chain, "eth_blockNumber", [])

      assert %RequestTerminal.UpstreamResponse{
               attempt:
                 %AttemptTerminal.Response{kind: :success, identity: %{dispatch_count: 2}} =
                   attempt,
               candidate_admission_count: 2,
               dispatch_count: 2
             } = RequestTerminals.recorded(ctx)

      assert attempt == ctx.public_response_attempt
    end

    test "system requests close in the fixed system evidence partition", %{chain: chain} do
      hold_open_cooldown()
      setup_providers([%{id: "closed", priority: 10, behavior: :healthy}])
      breaker_id = {Catalog.lookup_instance_id("public", chain, "closed"), :http}
      :ok = CircuitBreaker.open(breaker_id)
      assert %{state: :open} = CircuitBreaker.get_state(breaker_id)

      assert {:error, _error, ctx} =
               terminal_request(chain, "eth_blockNumber", [], request_origin: :system)

      assert %RequestTerminal.OrdinaryExhaustion{workload_key: "system_basic"} =
               RequestTerminals.recorded(ctx)
    end
  end

  defp terminal_request(chain, method, params, opts \\ []) do
    RequestPipeline.execute_via_channels(
      chain,
      method,
      params,
      struct!(
        %RequestOptions{profile: "public", strategy: :priority, timeout_ms: 2_000},
        opts
      )
    )
  end
end
