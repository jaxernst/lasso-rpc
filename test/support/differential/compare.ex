defmodule Lasso.Test.Differential.Compare do
  @moduledoc """
  Compares recordings exactly.

      compare --manifest FILE --left-build ID --right-build ID [--self] [--summary FILE] A... B

  Each `A` is a recording of the left build and `B` one of the right. With more than one `A`,
  each request identity's sessions, and what a test recorded outside them, agree when they
  agree with any of them: two runs of base that differ there show base racing, and the other
  build must take one of base's outcomes.

  Each recording must come from the build named for its side, on the same port block, and
  must contain exactly the tests the manifest lists, each completed with the state the
  manifest expects. `--self` compares two recordings of one build, to measure how far a build
  agrees with itself.

  Within a test, sessions are matched by request identity: how the client sent the request,
  or that a system caller or the test called the pipeline directly, the method, its parameters
  and request options. Sessions with the same identity are compared as a sorted multiset, so
  independent clients may start in any order. Matched sessions must be equal with `===` in
  what the client received, what the pipeline returned and every ledger stream; each differing
  field and each differing stream is its own difference. Client calls no session claimed,
  values a test records itself and arrivals no request sent must be equal too.

  The summary keeps what the gate needs across shards: whether the comparison was equal, the
  builds, the trace points each side reached and which tests reached each outcome.
  """

  alias Lasso.Test.Differential.Outcomes

  def main(args) do
    {opts, files} =
      OptionParser.parse!(args,
        strict: [
          manifest: :string,
          left_build: :string,
          right_build: :string,
          self: :boolean,
          summary: :string
        ]
      )

    manifest = opts |> Keyword.fetch!(:manifest) |> read()
    {left_files, [right_file]} = Enum.split(files, -1)
    [left | _] = lefts = Enum.map(left_files, &read/1)
    right = read(right_file)

    builds = {Keyword.fetch!(opts, :left_build), Keyword.fetch!(opts, :right_build)}

    for {recording, which} <- Enum.map(lefts, &{&1, "first"}) ++ [{right, "second"}],
        do: IO.puts("#{which}: build #{inspect(recording.build)}\n  #{summary(recording)}")

    failures =
      Enum.flat_map(lefts, &build(&1, elem(builds, 0), "first")) ++
        build(right, elem(builds, 1), "second") ++
        same_build(builds, Keyword.get(opts, :self, false)) ++
        Enum.flat_map(lefts, &port_block(&1, right)) ++
        Enum.flat_map(lefts, &tests(manifest, &1, "first")) ++
        tests(manifest, right, "second") ++
        differences(lefts, right)

    for failure <- failures, do: IO.puts(failure <> "\n")
    IO.puts("#{length(failures)} differences")

    if file = opts[:summary] do
      File.write!(
        file,
        :erlang.term_to_binary(%{
          equal: failures == [],
          differences: length(failures),
          builds: builds,
          hits: {left.hits, right.hits},
          outcomes: {Outcomes.reached(left), Outcomes.reached(right)}
        })
      )
    end

    if failures != [], do: System.halt(1)
  end

  def read(file), do: file |> File.read!() |> :erlang.binary_to_term()

  defp build(%{build: build}, build, _which), do: []

  defp build(recording, expected, which),
    do: [
      "BUILD the #{which} recording is #{inspect(recording.build)}, expected #{inspect(expected)}"
    ]

  defp same_build({build, build}, false),
    do: ["BUILD both sides name #{inspect(build)}; comparing a build with itself takes --self"]

  defp same_build({left, right}, true) when left != right,
    do: [
      "BUILD --self compares one build, but the sides name #{inspect(left)} and #{inspect(right)}"
    ]

  defp same_build(_builds, _self?), do: []

  # Upstream instance identifiers hash their URLs, and the order of instances on equal footing
  # follows those identifiers, so only runs on one port block compare.
  defp port_block(%{port: port}, %{port: port}) when is_binary(port) and port != "", do: []

  defp port_block(left, right),
    do: [
      "PORT BLOCK the runs used ports #{inspect(left.port)} and #{inspect(right.port)}; run both on one named block"
    ]

  defp tests(manifest, recording, which) do
    missing =
      for {label, expected} <- Enum.sort(manifest),
          Map.get(recording.labels, label) != expected,
          do:
            "TEST #{label}\n  expected #{expected} in the #{which} run, got #{inspect(Map.get(recording.labels, label, :not_run))}"

    extra =
      for label <- recording.labels |> Map.keys() |> Enum.sort(),
          not Map.has_key?(manifest, label),
          do: "TEST #{label}\n  ran in the #{which} run but the manifest does not list it"

    missing ++ extra
  end

  defp summary(recording) do
    labels = Enum.frequencies(Map.values(recording.labels))
    silent = Enum.count(recording.labels, fn {label, _} -> recording.sessions[label] == nil end)

    reached =
      recording
      |> Outcomes.reached()
      |> Map.new(fn {outcome, labels} -> {outcome, length(labels)} end)

    "tests #{inspect(labels)}, #{silent} without a session\n  reached #{inspect(reached)}"
  end

  defp differences([left | _] = lefts, right) do
    (Map.keys(left.labels) ++ Map.keys(right.labels))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn label ->
      any(lefts, &unmatched(&1, right, label)) ++
        sessions(label, Enum.map(lefts, &Map.get(&1.sessions, label, [])), right.sessions[label])
    end)
  end

  # What a test recorded outside its sessions.
  defp unmatched(left, right, label) do
    values(label, Map.get(left.values, label, []), Map.get(right.values, label, [])) ++
      multiset(label, "arrivals no request sent", left.background, right.background) ++
      multiset(label, "client calls no session claimed", left.unclaimed, right.unclaimed) ++
      notes(label, Map.get(left.notes, label, %{}), Map.get(right.notes, label, %{}))
  end

  # No differences when any left recording agrees; otherwise those against the first.
  defp any(lefts, differences) do
    found = Enum.map(lefts, differences)
    if Enum.member?(found, []), do: [], else: hd(found)
  end

  # Sessions of one request identity agree when they agree with that identity's sessions in any
  # left recording.
  defp sessions(label, lefts, right) do
    lefts = Enum.map(lefts, &Enum.group_by(&1, fn session -> session.identity end))
    right = Enum.group_by(right || [], & &1.identity)

    (Enum.flat_map(lefts, &Map.keys/1) ++ Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn identity ->
      b = group(right, identity)
      any(lefts, &requests(label, identity, group(&1, identity), b))
    end)
  end

  defp group(sessions, identity),
    do: sessions |> Map.get(identity, []) |> Enum.map(&Map.delete(&1, :identity)) |> Enum.sort()

  defp requests(label, identity, a, b) do
    head = "DIFF #{label}\n  request #{short(identity)}\n"

    cond do
      a === b ->
        []

      length(a) != length(b) ->
        [head <> "  #{length(a)} sessions against #{length(b)}"]

      true ->
        a
        |> Enum.zip(b)
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {{x, y}, n} -> session(head <> "  session #{n}\n", x, y) end)
    end
  end

  # Every field and every ledger stream that differs is reported on its own, so one difference
  # never stands for another.
  defp session(head, x, y) do
    fields =
      for field <- [:received, :answer, :facts],
          Map.get(x, field) !== Map.get(y, field),
          do: head <> "  #{field}\n" <> leaves(Map.get(x, field), Map.get(y, field))

    streams =
      for actor <- Enum.sort(Enum.uniq(Map.keys(x.ledger) ++ Map.keys(y.ledger))),
          Map.get(x.ledger, actor) !== Map.get(y.ledger, actor),
          do: head <> stream(actor, Map.get(x.ledger, actor, []), Map.get(y.ledger, actor, []))

    fields ++ streams
  end

  defp stream(actor, x, y) do
    differing =
      for {{p, q}, index} <- Enum.with_index(Enum.zip(x, y)), p !== q, do: index

    first = List.first(differing) || min(length(x), length(y))

    "  ledger of #{inspect(actor)}: #{length(x)} against #{length(y)} events, " <>
      "#{length(differing)} aligned positions differ, first at #{first}\n" <>
      leaves(Enum.at(x, first), Enum.at(y, first))
  end

  defp values(_label, a, b) when a === b, do: []

  defp values(label, a, b) do
    differing =
      for {{x, y}, index} <- Enum.with_index(Enum.zip(a, b)), x !== y, do: index

    first = List.first(differing) || min(length(a), length(b))

    [
      "DIFF #{label}\n  values: #{length(a)} against #{length(b)}, #{length(differing)} aligned differ, first at #{first}\n" <>
        leaves(Enum.at(a, first), Enum.at(b, first))
    ]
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
          "    first: #{inspect(Enum.take(only_a, 3), limit: 12, printable_limit: 80)}\n" <>
          "    second: #{inspect(Enum.take(only_b, 3), limit: 12, printable_limit: 80)}"
      ]
    end
  end

  defp notes(_label, a, b) when a === b, do: []

  defp notes(label, a, b),
    do: ["DIFF #{label}\n  fixture notes\n" <> leaves(a, b)]

  defp leaves(a, b) do
    paths = paths(a, b, [])

    shown =
      paths
      |> Enum.take(6)
      |> Enum.map_join("\n", fn {path, x, y} ->
        "    at #{inspect(Enum.reverse(path), limit: 20)}\n" <>
          "      first: #{inspect(x, limit: 30, printable_limit: 160)}\n" <>
          "      second: #{inspect(y, limit: 30, printable_limit: 160)}"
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
