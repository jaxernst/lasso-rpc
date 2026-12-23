System.put_env("HEDGE_KNOWN_REACHED", System.get_env("FILTER", "1"))
System.put_env("MOVE_ON_TIMEOUT", "0")
alias Lasso.Test.{EngineSimulation, HedgeFleet}
serial = %{settle: :first_accepted, max_sends: 3, hedge: :none}
within = Map.merge(serial, %{hedge: :budgeted})
spare = Map.merge(within, %{hedge_send: :spare})
cd = String.to_atom(System.get_env("CD", "default"))
for seed <- String.split(System.get_env("SEEDS"), ",") |> Enum.map(&String.to_integer/1) do
  %{fleet: fleet, hedge_after: h, spare?: sp} = HedgeFleet.draw(seed, cd)
  s = EngineSimulation.run(serial, 2_000, fleet, HedgeFleet.walk())
  x = EngineSimulation.run(if(sp, do: spare, else: within), 2_000, fleet, HedgeFleet.walk(hedge_after: h))
  IO.puts("== seed #{seed} hedge_after #{h}")
  for u <- fleet, do: IO.puts("  #{u.route}: #{u.kind} head #{inspect(u.head)} delay #{u.delay} gate #{inspect(u.gate)} catchup #{inspect(Map.get(u, :catchup))}")
  show = fn run ->
    run.log |> Enum.flat_map(fn
      {at, {:sent, id, r}} -> ["#{at} send##{id}->#{r}"]
      {at, {:refused, r}} -> ["#{at} refused@#{r}"]
      {at, {:event, {:result, id, res}}} -> ["#{at} ##{id} #{inspect(res) |> String.slice(0, 70)}"]
      {at, {:event, :timeout}} -> ["#{at} timeout"]
      {at, {:finish, f}} -> ["#{at} FINISH #{inspect(f.reply)}"]
      _ -> []
    end) |> Enum.join(" | ")
  end
  IO.puts("  serial: " <> show.(s))
  IO.puts("  hedged: " <> show.(x))
end
