defmodule Lasso.Discovery.ChainRegistryTest do
  use ExUnit.Case, async: true

  alias Lasso.Discovery.ChainRegistry
  alias Lasso.Providers.HeadEvidence

  @shipped_profile Path.expand("../../../config/profiles/public.yml", __DIR__)

  # The build accepts an edited public.yml, so the committed one is held to the registry here.
  test "the shipped profile and the host-only list give each registry chain one block time" do
    shipped_ids =
      @shipped_profile
      |> File.read!()
      |> String.split(~r/\r?\n---\r?\n/, parts: 2)
      |> List.last()
      |> YamlElixir.read_from_string!()
      |> Map.fetch!("chains")
      |> Enum.map(fn {_name, chain} -> Map.fetch!(chain, "chain_id") end)

    host_ids = Map.keys(ChainRegistry.host_block_times())

    assert shipped_ids -- Enum.uniq(shipped_ids) == [], "public.yml repeats a chain_id"

    assert host_ids -- ChainRegistry.known_ids() == [],
           "host-only chain the registry does not name"

    assert shipped_ids -- ChainRegistry.known_ids() == [],
           "public.yml ships a chain the registry does not name"

    for id <- ChainRegistry.known_ids() do
      shipped? = is_integer(ChainRegistry.shipped_block_time_ms(id))
      host? = id in host_ids

      assert shipped? != host?,
             "chain_id #{id}: set block_time_ms in public.yml if Lasso ships the chain, " <>
               "else give it a host-only block time, never both"

      refute host? and id in shipped_ids, "chain_id #{id} is shipped and also host-only"
    end
  end

  test "head comparison takes an explicit block_time_ms, else the shipped value, else 12 s" do
    assert HeadEvidence.block_time_ms(42_161, nil) == {:shipped, 250}
    assert HeadEvidence.block_time_ms(42_161, 2_000) == {:configured, 2_000}
    assert HeadEvidence.block_time_ms(31_337, nil) == {:default, 12_000}
    assert HeadEvidence.policy(42_161, 2_000).block_time_ms == 2_000
    assert HeadEvidence.policy(31_337, nil).block_time_ms == 12_000
  end

  test "lookups report shipped block times, and host-only values never reach routing" do
    assert {:ok, %{name: "arbitrum", block_time_ms: 250}} = ChainRegistry.lookup(42_161)
    assert ChainRegistry.block_time_ms_for(42_161) == 250
    assert ChainRegistry.block_time_ms_for_name("arbitrum") == 250

    assert {:ok, %{name: "polygon", block_time_ms: 2_000}} = ChainRegistry.lookup(137)
    assert ChainRegistry.block_time_ms_for(137) == 2_000
    assert ChainRegistry.block_time_ms_for_name("polygon") == 2_000
    assert ChainRegistry.shipped_block_time_ms(137) == nil
    assert HeadEvidence.block_time_ms(137, nil) == {:default, 12_000}

    assert ChainRegistry.lookup(31_337) == :unknown
    assert ChainRegistry.block_time_ms_for(31_337) == 12_000
  end
end
