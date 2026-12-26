defmodule Lasso.Config.DefaultProfileCoverageTest do
  @moduledoc """
  Every kind of read a shipped profile's chain offers reaches at least one provider by the
  providers' own declarations: at the newest block, 128 and 750 blocks back and genesis, and for
  `eth_getLogs` at every range a provider on the chain declares. A cell no provider serves is a
  read Lasso refuses before any send.
  """
  use ExUnit.Case, async: true

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.RPC.{HistoryFrom, RequestPipeline}
  alias Lasso.RPC.Providers.Capabilities

  @profiles_dir "config/profiles"
  @gap_fixture "test/fixtures/profiles/base_wide_logs_gap"

  @head 1_000_000_000
  @address "0x0000000000000000000000000000000000000001"

  @kinds [
    {:blocks, "eth_getBlockByNumber"},
    {:state, "eth_getBalance"},
    {:logs, "eth_getLogs"},
    {:trace, "trace_block"},
    {:debug, "debug_traceBlockByNumber"}
  ]
  @depths [newest: 0, back_128: 128, back_750: 750, genesis: :genesis]

  @base_wide "only PublicNode takes Base log ranges over 10,000; it keeps 2,000,000 blocks of logs"
  @arbitrum_wide "only Pocket takes Arbitrum log ranges over 1,000; it keeps 100,000,000 blocks of logs"
  @bsc_history "no free BSC provider keeps history past 10,000 blocks"

  # {profile, chain, kind, depth, range or :any, reason}
  @accepted_gaps [
    {"public", "base", :logs, :genesis, 50_000, @base_wide},
    {"public", "arbitrum", :logs, :genesis, 2_999, @arbitrum_wide},
    {"public", "bsc", :blocks, :genesis, :any, @bsc_history},
    {"public", "bsc", :state, :genesis, :any, @bsc_history},
    {"public", "bsc", :logs, :genesis, :any, @bsc_history},
    {"public", "bsc", :trace, :genesis, :any, @bsc_history},
    {"public", "bsc", :debug, :genesis, :any, @bsc_history}
  ]

  test "every shipped profile leaves no kind of read without a provider" do
    gaps = @profiles_dir |> load!() |> Enum.flat_map(&uncovered/1)
    unaccepted = Enum.reject(gaps, &accepted?/1)

    assert unaccepted == [],
           "No provider is declared to serve these reads:\n" <>
             Enum.map_join(unaccepted, "\n", &describe/1)

    stale = Enum.reject(@accepted_gaps, fn gap -> Enum.any?(gaps, &matches?(&1, gap)) end)

    assert stale == [],
           "These accepted gaps now have a provider; remove them:\n" <>
             Enum.map_join(stale, "\n", &inspect/1)
  end

  test "a Base section with no provider for wide log ranges fails the check" do
    gaps = @gap_fixture |> load!() |> Enum.flat_map(&uncovered/1)

    assert {"public", "base", :logs, :newest, 65_536} in gaps,
           Enum.map_join(gaps, "\n", &describe/1)

    assert Enum.all?(gaps, fn {_, _, kind, _, range} -> kind == :logs and range > 976 end)
  end

  defp load!(dir) do
    {:ok, profiles} = FileBackend.validate_all(dir)
    profiles
  end

  defp uncovered(profile) do
    for {chain, config} <- Enum.sort(profile.chains),
        providers <- [Enum.map(config.providers, &listed/1)],
        {kind, method} <- @kinds,
        offered?(providers, method),
        {depth, back} <- @depths,
        range <- ranges(kind, providers, method),
        not serves?(providers, method, params(method, back, range), profile.slug, config),
        do: {profile.slug, chain, kind, depth, range}
  end

  defp listed(provider),
    do: %{
      id: provider.id,
      capabilities: provider.capabilities,
      history_from: HistoryFrom.of_capabilities(provider.capabilities)
    }

  defp offered?(providers, method),
    do: Enum.any?(providers, &(Capabilities.supports_method?(method, &1.capabilities) == :ok))

  defp ranges(:logs, providers, method) do
    caps =
      for %{capabilities: %{limits: %{max_block_range: cap}}} = provider <- providers,
          is_integer(cap),
          offered?([provider], method),
          do: cap

    Enum.sort(Enum.uniq([1 | caps]))
  end

  defp ranges(_kind, _providers, _method), do: [nil]

  defp params("eth_getLogs", back, range) do
    {from, to} =
      if back == :genesis, do: {0, range}, else: {@head - back - range, @head - back}

    [%{"fromBlock" => hex(from), "toBlock" => hex(to)}]
  end

  defp params("eth_getBalance", back, nil), do: [@address, hex(height(back))]
  defp params("debug_traceBlockByNumber", back, nil), do: [hex(height(back)), %{}]
  defp params("eth_getBlockByNumber", back, nil), do: [hex(height(back)), false]
  defp params(_method, back, nil), do: [hex(height(back))]

  defp height(:genesis), do: 0
  defp height(back), do: @head - back

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

  defp serves?(providers, method, params, slug, config) do
    history = HistoryFrom.request(LassoCore.Analysis.block_facts(method, params), method, @head)
    ctx = fn provider -> %{provider_id: provider.id, profile: slug, chain_id: config.chain_id} end

    RequestPipeline.declared_refusal(providers, method, params, history, ctx) == :serves
  end

  defp accepted?(gap), do: Enum.any?(@accepted_gaps, &matches?(gap, &1))

  defp matches?({slug, chain, kind, depth, range}, {slug, chain, kind, depth, accepted, _reason}),
    do: accepted in [:any, range]

  defp matches?(_gap, _accepted), do: false

  defp describe({slug, chain, kind, depth, nil}),
    do: "  #{slug} #{chain}: #{kind} at #{depth}"

  defp describe({slug, chain, kind, depth, range}),
    do: "  #{slug} #{chain}: #{kind} at #{depth}, range #{range} blocks"
end
