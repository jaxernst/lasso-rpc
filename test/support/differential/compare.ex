defmodule Lasso.Test.Differential.Compare do
  @moduledoc """
  Compares what two builds show a client, an upstream and an operator.

      compare --left-build ID --right-build ID A B

  `A` is a recording of the left build and `B` one of the right, both run on one port block
  and over the same tests.

  Within a test, sessions are matched by request identity: how the client sent the request,
  or that a system caller or the test called the pipeline directly, the method, its parameters
  and request options. Sessions with the same identity are compared as a sorted multiset, so
  independent clients may start in any order. Matched sessions must agree exactly in what the
  client received (status, the headers Lasso writes, the body and its metadata) and in what
  each upstream was sent, in that upstream's order. Client calls no session claimed, arrivals
  no request sent, and each test's metric writes and warning and error logs must agree as
  multisets.

  Two runs of one build differ in two places, the build racing with itself: how many
  background head polls (block sync and backfill) a test records, where the distinct polls of
  one run must all be among the other's; and how many periodic identity probes reach an
  upstream within a test, where both runs must show the same distinct probes.

  A difference fails unless `@listed` names it: the test, the request by method and
  parameters, and what of it differs. A listed difference that does not appear fails too.
  """

  # The visible differences each approved ruling makes: the test, the request it names by
  # method and parameters, and the parts that differ, each `:received` or `{:sent, upstream}`;
  # `{nil, nil, [:operator]}` names the test's metric writes and logs.
  @listed %{
    "Lasso.Test.Harness.RequestSamplingTest test a claim peer's answer is served though the writes after it cross the deadline" =>
      {"ruling 1",
       [
         {"eth_getBalance", ["0x1111111111111111111111111111111111111111", "latest"],
          [:received]},
         {nil, nil, [:operator]}
       ]},
    "Lasso.Test.Harness.RequestSamplingTest test a head-policy answer is served though the writes after it cross the deadline" =>
      {"ruling 1",
       [{"eth_getBlockByNumber", ["latest", false], [:received]}, {nil, nil, [:operator]}]},
    "Lasso.Harness.MissingBlockRecoveryTest test an alternate's block is judged though the writes after it cross the deadline" =>
      {"ruling 1",
       [{"eth_getBlockByNumber", ["0x2712", false], [:received]}, {nil, nil, [:operator]}]}
  }

  def main(args) do
    {opts, files} =
      OptionParser.parse!(args, strict: [left_build: :string, right_build: :string])

    [left, right] = Enum.map(files, &read/1)
    builds = [Keyword.fetch!(opts, :left_build), Keyword.fetch!(opts, :right_build)]

    for {recording, which} <- [{left, "first"}, {right, "second"}],
        do: IO.puts("#{which}: build #{inspect(recording.build)}, #{summary(recording)}")

    failures =
      build(left, Enum.at(builds, 0), "first") ++
        build(right, Enum.at(builds, 1), "second") ++
        port_block(left, right) ++
        tests(left, right) ++
        differences(left, right)

    for failure <- failures, do: IO.puts(failure <> "\n")
    IO.puts("#{length(failures)} differences")

    if failures != [], do: System.halt(1)
  end

  def read(file), do: file |> File.read!() |> :erlang.binary_to_term()

  defp build(%{build: build}, build, _which), do: []

  defp build(recording, expected, which),
    do: [
      "BUILD the #{which} recording is #{inspect(recording.build)}, expected #{inspect(expected)}"
    ]

  # Upstream instance identifiers hash their URLs, and the order of instances on equal footing
  # follows those identifiers, so only runs on one port block compare.
  defp port_block(%{port: port}, %{port: port}) when is_binary(port) and port != "", do: []

  defp port_block(left, right),
    do: [
      "PORT BLOCK the runs used ports #{inspect(left.port)} and #{inspect(right.port)}; run both on one named block"
    ]

  defp tests(left, right) do
    {a, b} = {MapSet.new(Map.keys(left.labels)), MapSet.new(Map.keys(right.labels))}

    for {only, which} <- [{MapSet.difference(a, b), "first"}, {MapSet.difference(b, a), "second"}],
        label <- Enum.sort(only),
        do: "TEST #{label}\n  ran only in the #{which} run"
  end

  defp summary(recording) do
    labels = Enum.frequencies(Map.values(recording.labels))
    silent = Enum.count(recording.labels, fn {label, _} -> recording.sessions[label] == nil end)
    "tests #{inspect(labels)}, #{silent} without a session"
  end

  defp differences(left, right) do
    (Map.keys(left.labels) ++ Map.keys(right.labels))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn label ->
      {entry, listed} = Map.get(@listed, label, {nil, []})

      found =
        unmatched(left, right, label) ++
          sessions(label, left.sessions[label], right.sessions[label])

      {expected, unexpected} = Enum.split_with(found, &listed?(&1, listed))

      Enum.map(unexpected, &elem(&1, 1)) ++ missing(label, entry, listed, expected)
    end)
  end

  defp listed?({{method, params, part}, _text}, listed),
    do: Enum.any?(listed, fn {m, p, parts} -> m == method and p == params and part in parts end)

  defp listed?({:operator, _text}, listed),
    do: Enum.any?(listed, fn {m, _p, parts} -> m == nil and :operator in parts end)

  defp listed?(_found, _listed), do: false

  defp missing(label, entry, listed, expected) do
    seen = for {{method, params, part}, _text} <- expected, do: {method, params, part}

    seen =
      if Enum.any?(expected, &match?({:operator, _}, &1)),
        do: [{nil, nil, :operator} | seen],
        else: seen

    for {method, params, parts} <- listed,
        part <- parts,
        {method, params, part} not in seen,
        do:
          "LISTED #{entry} #{label}\n  #{method} #{inspect(params)} #{inspect(part)} did not differ"
  end

  # What a test showed outside its sessions.
  defp unmatched(left, right, label) do
    tagged(
      :background,
      multiset(label, "arrivals no request sent", unprobed(left, label), unprobed(right, label))
    ) ++
      tagged(
        :background,
        distinct(label, "identity probes", probes(left, label), probes(right, label))
      ) ++
      tagged(
        :unclaimed,
        multiset(label, "client calls no session claimed", left.unclaimed, right.unclaimed)
      ) ++
      tagged(:operator, multiset(label, "metric writes and logs", left.operator, right.operator))
  end

  defp tagged(tag, texts), do: Enum.map(texts, &{tag, &1})

  defp sessions(label, left, right) do
    left = Enum.group_by(left || [], & &1.identity)
    right = Enum.group_by(right || [], & &1.identity)

    (Map.keys(left) ++ Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn identity ->
      [a, b] = Enum.map([left, right], &group(&1, identity))

      if background_poll?(identity) and nested?(Enum.uniq(a), Enum.uniq(b)),
        do: [],
        else: requests(label, identity, a, b)
    end)
  end

  # A test records as many background head polls as fit its run, each of the kinds the other run
  # recorded.
  defp background_poll?({:system, caller, "eth_blockNumber", _request}),
    do: caller in ["block-sync", "backfill"]

  defp background_poll?(_identity), do: false

  defp nested?(a, b), do: a -- b == [] or b -- a == []

  defp group(sessions, identity),
    do:
      sessions
      |> Map.get(identity, [])
      |> Enum.map(&%{received: &1.received, sends: &1.sends})
      |> Enum.sort()

  defp requests(label, identity, a, b) do
    head = "DIFF #{label}\n  request #{short(identity)}\n"
    key = request_key(identity)

    cond do
      a === b ->
        []

      length(a) != length(b) ->
        [
          {{elem(key, 0), elem(key, 1), :sessions},
           head <> "  #{length(a)} sessions against #{length(b)}"}
        ]

      true ->
        a
        |> Enum.zip(b)
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {{x, y}, n} -> session(key, head <> "  session #{n}\n", x, y) end)
    end
  end

  defp request_key({_ingress, _route, method, {params, _opts}}), do: {method, params}
  defp request_key({_ingress, method, {params, _opts}}), do: {method, params}
  defp request_key(_identity), do: {nil, nil}

  # The received output and each upstream's sends are reported on their own, so one difference
  # never stands for another.
  defp session({method, params}, head, x, y) do
    received =
      if x.received === y.received,
        do: [],
        else: [
          {{method, params, :received}, head <> "  received\n" <> leaves(x.received, y.received)}
        ]

    sent =
      for upstream <- Enum.sort(Enum.uniq(Map.keys(x.sends) ++ Map.keys(y.sends))),
          Map.get(x.sends, upstream) !== Map.get(y.sends, upstream),
          do:
            {{method, params, {:sent, upstream}},
             head <>
               "  sent to #{inspect(upstream)}\n" <>
               leaves(Map.get(x.sends, upstream, []), Map.get(y.sends, upstream, []))}

    received ++ sent
  end

  defp multiset(label, what, left, right) do
    {a, b} = {Map.get(left, label, []), Map.get(right, label, [])}

    if a === b do
      []
    else
      {only_a, only_b} = {a -- b, b -- a}

      [
        "DIFF #{label}\n  #{what}: #{length(only_a)} only in the first run, " <>
          "#{length(only_b)} only in the second\n" <>
          "    first: #{inspect(Enum.take(only_a, 4), limit: 12, printable_limit: 120)}\n" <>
          "    second: #{inspect(Enum.take(only_b, 4), limit: 12, printable_limit: 120)}"
      ]
    end
  end

  # The probe scheduler visits each instance once per identity interval, so how many visits a
  # test's span holds depends on where the span starts.
  defp identity_probe?({_upstream, :http, "eth_chainId", [], _answer}), do: true
  defp identity_probe?(_arrival), do: false

  defp unprobed(recording, label),
    do: %{label => Enum.reject(Map.get(recording.background, label, []), &identity_probe?/1)}

  defp probes(recording, label),
    do: recording.background |> Map.get(label, []) |> Enum.filter(&identity_probe?/1)

  defp distinct(label, what, a, b) do
    {a, b} = {a |> Enum.uniq() |> Enum.sort(), b |> Enum.uniq() |> Enum.sort()}

    if a === b,
      do: [],
      else: [
        "DIFF #{label}\n  distinct #{what}\n" <>
          "    first: #{inspect(a -- b, limit: 12, printable_limit: 80)}\n" <>
          "    second: #{inspect(b -- a, limit: 12, printable_limit: 80)}"
      ]
  end

  defp leaves(a, b) do
    paths = paths(a, b, [])

    shown =
      paths
      |> Enum.take(6)
      |> Enum.map_join("\n", fn {path, x, y} ->
        "    at #{inspect(Enum.reverse(path), limit: 20)}\n" <>
          "      first: #{inspect(x, limit: 30, printable_limit: 200)}\n" <>
          "      second: #{inspect(y, limit: 30, printable_limit: 200)}"
      end)

    if length(paths) > 6, do: shown <> "\n    and #{length(paths) - 6} more leaves", else: shown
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
