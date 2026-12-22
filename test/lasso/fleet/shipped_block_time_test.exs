defmodule Lasso.FleetShippedBlockTimeTest do
  use ExUnit.Case, async: true

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.{MonitoringDefaults, ObservationConfig}
  alias Lasso.Discovery.ChainRegistry
  alias Lasso.Fleet
  alias Lasso.Observations.{HeadCadence, HeadComparison}
  alias Lasso.Providers.{HeadEvidence, ObservationPolicy}

  # Arbitrum One, which the shipped profile lists with `block_time_ms: 250`.
  @shipped 42_161

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "lasso-shipped-block-time-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # Two profiles on the same shipped chain: one leaves `block_time_ms` out, the other sets the
  # shipped value by hand. Head comparison must be identical in both, so a profile that leaves
  # the value out routes exactly as one that sets it: the policy, and from it the round credit,
  # the band, the credit for a fixed block and the reference window. Head polling must still
  # follow the profile's own field: the profile without it stores no block time and keeps the
  # default 12 s effective interval and freshness, and its upstream carries no block time.
  test "a shipped chain without block_time_ms compares heads as with the shipped value set by hand",
       %{dir: dir} do
    write_profile(dir, "public", nil)
    write_profile(dir, "manual", 250)

    assert {:ok, documents} = FileBackend.validate_all(dir)
    assert {:ok, fleet} = Fleet.build(documents)

    unset = plan(fleet, "public")
    manual = plan(fleet, "manual")

    assert unset.head_scope.policy == manual.head_scope.policy
    assert unset.head_scope.policy == HeadEvidence.policy(@shipped, 250)
    assert HeadEvidence.policy(@shipped, nil) == HeadEvidence.policy(@shipped, 250)

    for plan <- [unset, manual] do
      policy = plan.head_scope.policy
      assert policy.block_time_ms == 250
      assert HeadComparison.agreement_blocks(policy) == 8
      assert HeadCadence.with_seed(nil, policy.block_time_ms, 0).credit_block_time_ms == 125
      assert policy.reference_freshness_ms == 30_000
    end

    unset_chain = fleet.profiles |> Map.fetch!("public") |> Map.fetch!(@shipped)
    manual_chain = fleet.profiles |> Map.fetch!("manual") |> Map.fetch!(@shipped)

    assert unset_chain.block_time_ms == nil
    assert polling(unset_chain) == {12_000, 30_000}
    assert MonitoringDefaults.default_probe_interval_ms(nil) == 12_000
    assert polling(manual_chain) == {5_000, 30_000}

    upstreams =
      for {{:instance, _id}, %{chain_id: @shipped} = instance} <- fleet.rows,
          into: %{},
          do: {instance.url, instance.block_time_ms}

    assert upstreams == %{
             "https://public.example.com" => nil,
             "https://manual.example.com" => 250
           }
  end

  test "an explicit block_time_ms wins over the shipped value, and an unknown chain assumes 12 s" do
    assert HeadEvidence.block_time_ms(@shipped, nil) == {:shipped, 250}
    assert HeadEvidence.block_time_ms(@shipped, 2_000) == {:configured, 2_000}
    assert HeadEvidence.block_time_ms(31_337, nil) == {:default, 12_000}
    assert HeadEvidence.policy(@shipped, 2_000).block_time_ms == 2_000
    assert HeadEvidence.policy(31_337, nil).block_time_ms == 12_000
  end

  test "client observation freshness for an unset chain stays at the 12 s value" do
    assert HeadEvidence.policy(@shipped, nil).reference_freshness_ms == 30_000
    assert HeadEvidence.reference_freshness_ms(nil) == 48_000
    assert HeadEvidence.reference_freshness_ms(250) == 30_000
  end

  test "the chain registry reports shipped block times, and host-only values never reach routing" do
    assert {:ok, %{name: "arbitrum", block_time_ms: 250}} = ChainRegistry.lookup(@shipped)
    assert ChainRegistry.block_time_ms_for(@shipped) == 250
    assert ChainRegistry.block_time_ms_for_name("arbitrum") == 250

    assert {:ok, %{name: "polygon", block_time_ms: 2_000}} = ChainRegistry.lookup(137)
    assert ChainRegistry.block_time_ms_for(137) == 2_000
    assert ChainRegistry.block_time_ms_for_name("polygon") == 2_000
    assert ChainRegistry.shipped_block_time_ms(137) == nil
    assert HeadEvidence.block_time_ms(137, nil) == {:default, 12_000}
    assert HeadEvidence.policy(137, nil).block_time_ms == 12_000

    assert ChainRegistry.lookup(31_337) == :unknown
    assert ChainRegistry.block_time_ms_for(31_337) == 12_000
  end

  # The head-poll interval the block-sync worker coalesces for the chain's upstream, and the
  # observation freshness it applies.
  defp polling(%{providers: [provider]} = chain) do
    policy = ObservationConfig.resolve(chain, provider)
    {ObservationPolicy.coalesce([policy], false).poll_interval_ms, policy.evidence_freshness_ms}
  end

  defp plan(fleet, profile), do: Map.fetch!(fleet.rows, {:routing_plan, profile, @shipped})

  defp write_profile(dir, slug, block_time_ms) do
    block_time = if block_time_ms, do: "\n    block_time_ms: #{block_time_ms}", else: ""

    File.write!(Path.join(dir, "#{slug}.yml"), """
    ---
    name: #{slug}
    slug: #{slug}
    ---
    chains:
      arbitrum:
        chain_id: #{@shipped}#{block_time}
        providers:
          - id: #{slug}-upstream
            name: Upstream
            url: https://#{slug}.example.com
    """)
  end
end
