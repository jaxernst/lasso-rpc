defmodule Lasso.Test.Differential.Compare do
  @moduledoc """
  Compares two recordings exactly.

  Both recordings must run on the same port block and the same tests with the same results,
  and every trace point must have fired in each. Within a test, sessions are matched by request identity: how the
  client sent the request (or that the test called the pipeline directly), the method, its
  parameters and request options. Sessions with the same identity are compared as a sorted
  multiset, so independent clients may start in any order. Matched sessions must be equal
  with `===` in what the client received, what the pipeline returned and every ledger stream.
  Values a test records itself must be equal and in the same order.

  With `--coverage`, each recording must also reach every scenario in `@minimums`.
  """

  @minimums [
    recovery: 1,
    head_policy: 1,
    claim_peer: 1,
    signed_bytes_once: 1,
    caller_abandoned: 1,
    ws_disconnect: 1,
    slowed_census: 1,
    slowed_decision: 1,
    slowed_capacity: 1
  ]

  def main(args) do
    {coverage?, [left, right]} =
      case args do
        ["--coverage" | files] -> {true, files}
        files -> {false, files}
      end

    {left, right} = {read(left), read(right)}

    for {recording, which} <- [{left, "first"}, {right, "second"}],
        do:
          IO.puts(
            "#{which}: build #{inspect(Map.get(recording, :build))}\n  #{summary(recording)}"
          )

    failures =
      port_block(left, right) ++
        unfired(left, "first") ++
        unfired(right, "second") ++
        short(left, "first", coverage?) ++
        short(right, "second", coverage?) ++
        differences(left, right)

    for failure <- failures, do: IO.puts(failure <> "\n")
    IO.puts("#{length(failures)} differences")
    if failures != [], do: System.halt(1)
  end

  def read(file), do: file |> File.read!() |> :erlang.binary_to_term()

  # Upstream instance identifiers hash their URLs, and the order of instances on equal footing
  # follows those identifiers, so only runs on one port block compare.
  defp port_block(%{port: port}, %{port: port}), do: []

  defp port_block(left, right),
    do: [
      "PORT BLOCK the runs used ports #{inspect(Map.get(left, :port))} and #{inspect(Map.get(right, :port))}; run both on one block"
    ]

  defp unfired(recording, which) do
    for {{module, function, arity} = mfa, 0} <- recording.hits,
        mfa in Lasso.Test.Differential.Recorder.required_trace_points(),
        do: "TRACE POINT #{inspect(module)}.#{function}/#{arity} never ran in the #{which} run"
  end

  @doc "Counts each scenario the minimums ask for."
  def counts(recording) do
    sessions = recording.sessions |> Map.values() |> List.flatten()
    notes = recording.notes

    %{
      sessions: length(sessions),
      recovery: Enum.count(sessions, &emitted?(&1, [:lasso, :rpc, :null_recovery, :decision])),
      head_policy: Enum.count(sessions, &(&1.facts[:head_policy] == true)),
      claim_peer:
        Enum.count(sessions, &match?({:done, outcome} when outcome != nil, &1.facts[:claim])),
      signed_bytes_once: Enum.count(sessions, &(&1.facts[:classified_by] == :signed_bytes)),
      caller_abandoned: Enum.count(sessions, &(&1.received == :abandoned)),
      ws_disconnect:
        Enum.count(
          sessions,
          &Enum.any?(Map.get(&1.ledger, :upstreams, []), fn e -> ws_disconnect?(e) end)
        ),
      slowed_census: Map.get(notes, {:slowed, [:lasso, :rpc, :claim_audit, :census]}, 0),
      slowed_decision: Map.get(notes, {:slowed, [:lasso, :rpc, :claim_audit, :decision]}, 0),
      slowed_capacity: Map.get(notes, {:slowed, [:lasso, :rpc, :upstream_capacity]}, 0),
      background_arrivals: recording.background |> Map.values() |> List.flatten() |> length()
    }
  end

  defp emitted?(session, event) do
    session.ledger
    |> Map.values()
    |> Enum.any?(fn events ->
      Enum.any?(events, &match?({:telemetry, :execute, [^event | _]}, &1))
    end)
  end

  defp ws_disconnect?({:arrival, _, :ws, _, _, {:disconnect, _}}), do: true
  defp ws_disconnect?(_event), do: false

  defp summary(recording) do
    labels = Enum.frequencies(Map.values(recording.labels))
    silent = Enum.count(recording.labels, fn {label, _} -> recording.sessions[label] == nil end)

    "tests #{inspect(labels)}, #{silent} without a client session\n  reached #{inspect(counts(recording))}"
  end

  defp short(_recording, _which, false), do: []

  defp short(recording, which, true) do
    counts = counts(recording)

    for {name, minimum} <- @minimums,
        counts[name] < minimum,
        do: "COVERAGE #{which} run: #{name} reached #{counts[name]} times, below #{minimum}"
  end

  defp differences(left, right) do
    labels = Enum.sort(Enum.uniq(Map.keys(left.labels) ++ Map.keys(right.labels)))

    Enum.flat_map(labels, fn label ->
      case {Map.get(left.labels, label), Map.get(right.labels, label)} do
        {nil, _} ->
          ["DIFF #{label}\n  only in the second run"]

        {_, nil} ->
          ["DIFF #{label}\n  only in the first run"]

        {a, b} ->
          result =
            if a == b,
              do: [],
              else: ["DIFF #{label}\n  test #{a} in the first run, #{b} in the second"]

          result ++
            values(label, Map.get(left.values, label, []), Map.get(right.values, label, [])) ++
            background(
              label,
              Map.get(left.background, label, []),
              Map.get(right.background, label, [])
            ) ++
            sessions(label, Map.get(left.sessions, label, []), Map.get(right.sessions, label, []))
      end
    end)
  end

  defp sessions(label, left, right) do
    left = Enum.group_by(left, & &1.identity)
    right = Enum.group_by(right, & &1.identity)

    (Map.keys(left) ++ Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn identity ->
      a = left |> Map.get(identity, []) |> Enum.map(&Map.delete(&1, :identity)) |> Enum.sort()
      b = right |> Map.get(identity, []) |> Enum.map(&Map.delete(&1, :identity)) |> Enum.sort()

      if a === b,
        do: [],
        else: ["DIFF #{label}\n  request #{short(identity)}\n" <> detail(a, b)]
    end)
  end

  defp values(_label, a, b) when a === b, do: []

  defp values(label, a, b) do
    index = Enum.find_index(Enum.zip(a, b), fn {x, y} -> x !== y end) || min(length(a), length(b))

    [
      "DIFF #{label}\n  value #{index} (#{length(a)} against #{length(b)})\n" <>
        leaves(Enum.at(a, index), Enum.at(b, index))
    ]
  end

  defp background(_label, a, b) when a === b, do: []

  defp background(label, a, b) do
    {only_a, only_b} = {a -- b, b -- a}

    [
      "DIFF #{label}\n  arrivals no client sent: #{length(only_a)} only in the first run, " <>
        "#{length(only_b)} only in the second\n" <>
        "    first: #{inspect(Enum.take(only_a, 3), limit: 12, printable_limit: 80)}\n" <>
        "    second: #{inspect(Enum.take(only_b, 3), limit: 12, printable_limit: 80)}"
    ]
  end

  defp detail(a, b) when length(a) != length(b),
    do: "  #{length(a)} sessions against #{length(b)}"

  defp detail(a, b) do
    {x, y} = a |> Enum.zip(b) |> Enum.find(fn {x, y} -> x !== y end)
    field = Enum.find([:received, :answer, :ledger, :facts], &(Map.get(x, &1) !== Map.get(y, &1)))
    field(field, Map.get(x, field), Map.get(y, field))
  end

  defp field(:ledger, a, b) do
    actor = Enum.find(Enum.uniq(Map.keys(a) ++ Map.keys(b)), &(Map.get(a, &1) !== Map.get(b, &1)))
    {x, y} = {Map.get(a, actor, []), Map.get(b, actor, [])}
    index = Enum.find_index(Enum.zip(x, y), fn {p, q} -> p !== q end) || min(length(x), length(y))

    "  ledger of #{inspect(actor)} from position #{index} (#{length(x)} against #{length(y)})\n" <>
      leaves(Enum.at(x, index), Enum.at(y, index))
  end

  defp field(field, a, b), do: "  #{field}\n" <> leaves(a, b)

  defp leaves(a, b) do
    a
    |> paths(b, [])
    |> Enum.take(6)
    |> Enum.map_join("\n", fn {path, x, y} ->
      "    at #{inspect(Enum.reverse(path), limit: 20)}\n" <>
        "      first: #{inspect(x, limit: 30, printable_limit: 160)}\n" <>
        "      second: #{inspect(y, limit: 30, printable_limit: 160)}"
    end)
  end

  defp paths(a, b, _path) when a === b, do: []

  defp paths(a, b, path) when is_map(a) and is_map(b) do
    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.flat_map(&paths(Map.get(a, &1, :missing), Map.get(b, &1, :missing), [&1 | path]))
  end

  defp paths(a, b, path) when is_tuple(a) and is_tuple(b) and tuple_size(a) == tuple_size(b),
    do: paths(Tuple.to_list(a), Tuple.to_list(b), path)

  defp paths(a, b, path) when is_list(a) and is_list(b) and length(a) == length(b) do
    a
    |> Enum.zip(b)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{x, y}, index} -> paths(x, y, [index | path]) end)
  end

  defp paths(a, b, path), do: [{path, a, b}]

  defp short(identity), do: inspect(identity, limit: 12, printable_limit: 120)
end
