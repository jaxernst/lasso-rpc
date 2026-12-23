defmodule Lasso.RPC.LocalHeadSimulationTest do
  use ExUnit.Case, async: true

  alias Lasso.Testing.LocalHeadSimulation, as: Sim

  @moduletag timeout: 600_000

  @honest [
    %{id: "a", lag: {60, 350}},
    %{id: "b", lag: {100, 500}},
    %{id: "c", lag: {150, 700}}
  ]

  defp feed(providers), do: Enum.map(providers, &Map.put(&1, :ws, true))

  defp chain(:two), do: %{slot_ms: 2_000, configured_ms: 2_000, duration_ms: 600_000}
  defp chain(:twelve), do: %{slot_ms: 12_000, configured_ms: 12_000, duration_ms: 1_800_000}

  defp scenarios do
    base =
      for c <- [:two, :twelve],
          rate <- [16, 1, 0.25],
          {feed?, ps} <- [{"feed", feed(@honest)}, {"no feed", @honest}] do
        {"#{c} #{rate}/s #{feed?}", Map.merge(chain(c), %{rate: rate, providers: ps}),
         [:saved_at_16]}
      end

    at16 = fn c, extra ->
      Map.merge(chain(c), Map.merge(%{rate: 16, providers: feed(@honest)}, extra))
    end

    late = [
      %{id: "a", lag: {60, 350}},
      %{id: "b", lag: {100, 500}},
      %{id: "late", lag: {1_000, 1_300}, kind: :late}
    ]

    (base ++
       for c <- [:two, :twelve] do
         [
           {"#{c} missed slots",
            at16.(c, %{missed: MapSet.new(Enum.filter(0..2_000, &(rem(&1, 13) == 5)))}), []},
           {"#{c} one provider 1 s late", at16.(c, %{providers: feed(late)}), []},
           {"#{c} early blocks 126 ms", at16.(c, %{early_ms: 126}), []},
           {"#{c} wrong configured block time",
            at16.(c, %{configured_ms: if(c == :two, do: 12_000, else: 2_000)}), []},
           {"#{c} one lying provider of three",
            at16.(c, %{
              providers:
                feed(Enum.take(@honest, 2) ++ [%{id: "liar", lag: {50, 100}, kind: :liar}])
            }), []},
           {"#{c} first provider shifts its timestamps",
            at16.(c, %{
              strategy: :priority,
              providers:
                feed([
                  %{id: "shift", lag: {1_000, 1_020}, kind: {:shifted, 1_000}}
                  | Enum.take(@honest, 2)
                ])
            }), []},
           {"#{c} wrong-chain provider of three",
            at16.(c, %{
              providers:
                feed(
                  Enum.take(@honest, 2) ++ [%{id: "wrong", lag: {50, 100}, kind: :wrong_chain}]
                )
            }), []},
           {"#{c} provider goes back 3 blocks",
            at16.(c, %{
              providers:
                feed(
                  Enum.take(@honest, 2) ++
                    [
                      %{
                        id: "back",
                        lag: {50, 100},
                        kind: {:back, 1_900_000_100_000, 1_900_000_200_000, 3}
                      }
                    ]
                )
            }), []},
           {"#{c} provider drops to 0x0",
            at16.(c, %{
              providers:
                feed(
                  Enum.take(@honest, 2) ++
                    [
                      %{
                        id: "zero",
                        lag: {50, 100},
                        kind: {:back, 1_900_000_100_000, 1_900_000_200_000, :zero}
                      }
                    ]
                )
            }), []},
           {"#{c} stuck newHeads replay",
            at16.(c, %{
              providers:
                feed(
                  Enum.take(@honest, 2) ++
                    [%{id: "stuck", lag: {50, 100}, kind: {:replay, 1_900_000_100_000}}]
                )
            }), []},
           {"#{c} two replicas 16/s", at16.(c, %{replicas: 2}), [:replicas]},
           {"#{c} two replicas 1/s", at16.(c, %{replicas: 2, rate: 1}), [:replicas]}
         ] ++
           for skew <- [-1_000, -250, 250, 1_000] do
             {"#{c} host clock #{skew} ms", at16.(c, %{skew_ms: skew}), []}
           end
       end)
    |> List.flatten()
  end

  defp fast(configured) do
    %{
      slot_ms: 200,
      coarse: true,
      configured_ms: configured,
      duration_ms: 300_000,
      rate: 16,
      providers:
        feed([%{id: "a", lag: {20, 120}}, %{id: "b", lag: {30, 150}}, %{id: "c", lag: {40, 200}}])
    }
  end

  test "the hold meets the bar in every scenario" do
    results =
      for {name, opts, tags} <- scenarios() do
        {name, opts, tags, Sim.run(opts)}
      end

    report(results)

    for {name, opts, tags, %{off: off, hold: hold}} <- results do
      assert hold.old_a == 0, "#{name}: #{hold.old_a} answers two or more blocks old"
      assert hold.held_old == 0, "#{name}: #{hold.held_old} held answers were already old"

      # Below 16 reads a second one seed is too few reads to compare. Main can answer two or
      # more blocks old where local answers one block old, so both count as old here.
      if opts.rate == 16,
        do:
          assert(
            hold.old_a + hold.old_b <= off.old_a + off.old_b,
            "#{name}: #{hold.old_b} slightly old vs #{off.old_a + off.old_b} old on main"
          )

      unless :replicas in tags,
        do: assert(hold.backwards == 0, "#{name}: #{hold.backwards} answers went backwards")

      if :saved_at_16 in tags and opts.rate == 16,
        do: assert(hold.held / hold.reads >= 0.5, "#{name}: saved #{hold.held}/#{hold.reads}")
    end
  end

  test "a chain with 200 ms blocks never holds, whatever its configured block time" do
    for configured <- [200, 2_000] do
      %{hold: hold, floor: floor} = Sim.run(fast(configured))
      assert hold.held == 0
      assert hold == floor
    end
  end

  defp report(results) do
    case System.get_env("LOCAL_HEAD_SIM_OUT") do
      nil ->
        :ok

      path ->
        rows =
          for {name, opts, _tags, r} <- results do
            cost = fn p -> if p == :off, do: r.off.calls, else: 2 * r[p].calls end

            cells =
              for p <- [:off, :floor, :hold] do
                s = r[p]
                saved = if p == :hold, do: "#{round(100 * s.held / s.reads)}% / ", else: ""
                "#{saved}#{s.old_a} / #{s.old_b} / #{s.backwards} (#{s.max_back}) / #{s.errors}"
              end

            "| #{name} | #{r.hold.reads} | " <>
              Enum.join(cells, " | ") <>
              " | #{cost.(:off)} / #{cost.(:floor)} / #{cost.(:hold)} | #{r.hold.held_old} |" <>
              if(opts[:replicas], do: " two replicas", else: "")
          end

        File.write!(
          path,
          [
            "| Scenario | Reads | Main off: old A / old B / back (max) / errors | Local today | Hold: saved / old A / old B / back (max) / errors | Cost units off / local / hold | Held already old |\n",
            "|---|---|---|---|---|---|---|\n",
            Enum.join(rows, "\n"),
            "\n"
          ]
        )
    end
  end
end
