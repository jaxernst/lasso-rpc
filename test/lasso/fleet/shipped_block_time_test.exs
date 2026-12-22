defmodule Lasso.FleetShippedBlockTimeTest do
  use ExUnit.Case, async: true

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ObservationConfig
  alias Lasso.Fleet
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

  # Head comparison takes the shipped value, but head polling follows the profile's own field: a
  # profile that leaves it out on a shipped chain keeps the default 12 s interval and 30 s
  # freshness, while one that sets the shipped value by hand polls every 5 s.
  test "a shipped chain without block_time_ms keeps the default head-poll interval", %{dir: dir} do
    write_profile(dir, "public", nil)
    write_profile(dir, "manual", 250)

    assert {:ok, documents} = FileBackend.validate_all(dir)
    assert {:ok, fleet} = Fleet.build(documents)

    assert polling(fleet, "public") == {12_000, 30_000}
    assert polling(fleet, "manual") == {5_000, 30_000}
  end

  test "an explicit block_time_ms wins over the shipped value, and an unknown chain assumes 12 s" do
    assert HeadEvidence.block_time_ms(@shipped, nil) == {:shipped, 250}
    assert HeadEvidence.block_time_ms(@shipped, 2_000) == {:configured, 2_000}
    assert HeadEvidence.block_time_ms(31_337, nil) == {:default, 12_000}
    assert HeadEvidence.policy(@shipped, 2_000).block_time_ms == 2_000
    assert HeadEvidence.policy(31_337, nil).block_time_ms == 12_000
  end

  # The head-poll interval the block-sync worker coalesces for the chain's upstream, and the
  # observation freshness it applies.
  defp polling(fleet, profile) do
    %{providers: [provider]} =
      chain = fleet.profiles |> Map.fetch!(profile) |> Map.fetch!(@shipped)

    policy = ObservationConfig.resolve(chain, provider)
    {ObservationPolicy.coalesce([policy], false).poll_interval_ms, policy.evidence_freshness_ms}
  end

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
