defmodule Lasso.Test.Differential.Compare do
  @moduledoc """
  Compares recordings exactly.

      compare --manifest FILE --left-build ID --right-build ID [--self]
              [--summary FILE --shard ID] A B

  `A` is a recording of the left build and `B` one of the right.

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

  Two runs of base differ in four places, base racing with itself, and each is allowed by its
  own narrow pattern: which instance a head reference names, which is erased; which process
  releases a lease, whose release is kept with the session but not with the process; how
  many background head polls (block sync and backfill) a test records, where the distinct
  polls of one run must all be among the other's; and how many periodic identity probes reach
  an upstream within a test, where both runs must show the same distinct probes. Any other
  difference fails.

  An approved ruling changes behaviour against base on purpose, and the comparison expects
  exactly that change (`@ruled`, `@repeated_release`). A test carrying a ruled request ends on
  base as it names, failing when it pins the ruling, and the named request differs from base in
  exactly the fields and ledger streams it lists, every one of them. A ruling that removes a
  repeated release drops that repeat from base, and its pin must show base repeating it.
  `--self` compares two runs of one build under that build's own manifest and expects none of
  them.

  The summary keeps what the gate needs across shards: whether the comparison was equal, the
  builds, whether it compared a build with itself, the shard and the digest of the manifest it
  was compared under, the trace points each side reached and which tests reached each outcome.
  """

  alias Lasso.Test.Differential.Outcomes

  # The requests of each approved ruling that harness traffic reaches: the test, the request it
  # names by method and parameters, the fields and ledger streams in which that request differs
  # from base, and how the test ends on base. A pin of the ruling fails there; a test that only
  # carries the changed request passes.
  @ruled %{
    "Lasso.Test.Harness.RequestSamplingTest test a claim peer's answer is served though the writes after it cross the deadline" =>
      {1, "eth_getBalance", ["0x1111111111111111111111111111111111111111", "latest"],
       [:received, :answer, :facts, :releases, :requester], :failed},
    "Lasso.Test.Harness.RequestSamplingTest test a head-policy answer is served though the writes after it cross the deadline" =>
      {1, "eth_getBlockByNumber", ["latest", false], [:received, :answer, :releases, :requester],
       :failed},
    "Lasso.Harness.MissingBlockRecoveryTest test an alternate's block is judged though the writes after it cross the deadline" =>
      {1, "eth_getBlockByNumber", ["0x2712", false], [:received, :answer, :releases, :requester],
       :failed},
    "Lasso.Harness.MissingBlockRecoveryTest test an alternate's null is judged though the writes after it cross the deadline" =>
      {1, "eth_getBlockByNumber", ["0x2712", false], [:releases, :requester], :failed},
    "Lasso.Test.Harness.SendPolicyTest test signed envelope methods stay in the transaction set and ambiguous responses end indeterminate" =>
      {7, "vendor_submission_1",
       ["0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"],
       [{:requester, 1}], :passed}
  }

  # The tests in which base releases a locally settled claim's original twice.
  @repeated_release [
    "Lasso.Test.Harness.DifferentialScenariosTest test a claim audit whose decision writer is slowed past the deadline"
  ]

  def main(args) do
    {opts, files} =
      OptionParser.parse!(args,
        strict: [
          manifest: :string,
          left_build: :string,
          right_build: :string,
          self: :boolean,
          summary: :string,
          shard: :string
        ]
      )

    manifest_file = Keyword.fetch!(opts, :manifest)
    manifest = read(manifest_file)
    [left, right] = Enum.map(files, &read/1)

    builds = {Keyword.fetch!(opts, :left_build), Keyword.fetch!(opts, :right_build)}
    self? = Keyword.get(opts, :self, false)

    for {recording, which} <- [{left, "first"}, {right, "second"}],
        do: IO.puts("#{which}: build #{inspect(recording.build)}\n  #{summary(recording)}")

    failures =
      build(left, elem(builds, 0), "first") ++
        build(right, elem(builds, 1), "second") ++
        same_build(builds, self?) ++
        port_block(left, right) ++
        tests(manifest, left, "first", not self?) ++
        tests(manifest, right, "second", false) ++
        differences(left, right, self?)

    for failure <- failures, do: IO.puts(failure <> "\n")
    IO.puts("#{length(failures)} differences")

    if file = opts[:summary] do
      File.write!(
        file,
        :erlang.term_to_binary(%{
          equal: failures == [],
          differences: length(failures),
          builds: builds,
          self: self?,
          shard: Keyword.fetch!(opts, :shard),
          manifest:
            :crypto.hash(:sha256, File.read!(manifest_file)) |> Base.encode16(case: :lower),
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

  defp tests(manifest, recording, which, base?) do
    missing =
      for {label, listed} <- Enum.sort(manifest),
          expected = if(base?, do: base_state(label, listed), else: listed),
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

  defp differences(left, right, self?) do
    (Map.keys(left.labels) ++ Map.keys(right.labels))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn label ->
      unmatched(left, right, label) ++
        sessions(label, left.sessions[label], right.sessions[label], self?)
    end)
  end

  # What a test recorded outside its sessions.
  defp unmatched(left, right, label) do
    values(label, Map.get(left.values, label, []), Map.get(right.values, label, [])) ++
      multiset(label, "arrivals no request sent", unprobed(left, label), unprobed(right, label)) ++
      distinct(label, "identity probes", probes(left, label), probes(right, label)) ++
      multiset(label, "client calls no session claimed", left.unclaimed, right.unclaimed) ++
      notes(label, Map.get(left.notes, label, %{}), Map.get(right.notes, label, %{}))
  end

  defp sessions(label, left, right, self?) do
    left = Enum.group_by(left || [], & &1.identity)
    right = Enum.group_by(right || [], & &1.identity)

    (Map.keys(left) ++ Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn identity ->
      [a, b] = Enum.map([left, right], &(&1 |> group(identity) |> Enum.map(fn s -> erase(s) end)))

      {a, repeats} =
        if self? or label not in @repeated_release, do: {a, 0}, else: once_released(a)

      cond do
        background_poll?(identity) and nested?(Enum.uniq(a), Enum.uniq(b)) ->
          []

        ruled = not self? and ruled(label, identity) ->
          ruled_request(label, identity, a, b, ruled)

        true ->
          requests(label, identity, a, b)
      end ++ repeat_shown(label, identity, repeats, self?)
    end)
  end

  defp ruled(label, {_ingress, _route, method, {params, _opts}}) do
    case Map.fetch(@ruled, label) do
      {:ok, {_ruling, ^method, ^params, _differs, _base} = ruled} -> ruled
      _other -> nil
    end
  end

  defp ruled(_label, _identity), do: nil

  defp base_state(label, listed) do
    case Map.fetch(@ruled, label) do
      {:ok, {_ruling, _method, _params, _differs, base}} -> base
      :error -> listed
    end
  end

  defp ruled_request(label, identity, a, b, {ruling, _method, _params, differs, _base}) do
    found =
      if length(a) == length(b),
        do: a |> Enum.zip(b) |> Enum.flat_map(fn {x, y} -> differing(x, y) end) |> Enum.uniq(),
        else: :sessions

    if found != :sessions and Enum.sort(found) == Enum.sort(differs),
      do: [],
      else: [
        "RULING #{ruling} #{label}\n  request #{short(identity)}\n  " <>
          "differs from base in #{inspect(found)}, expected exactly #{inspect(differs)}"
      ]
  end

  defp differing(x, y) do
    fields =
      for field <- [:received, :answer, :facts],
          Map.get(x, field) !== Map.get(y, field),
          do: field

    streams =
      for actor <- Enum.uniq(Map.keys(x.ledger) ++ Map.keys(y.ledger)),
          Map.get(x.ledger, actor) !== Map.get(y.ledger, actor),
          do: actor

    fields ++ streams
  end

  # Base releases the original a claim audit settled as a local terminal held, then again as
  # the last error it was replaced by. For each lease released as a local terminal, one
  # replacement release of that lease is dropped from base, and only in the named scenario.
  # Releases are sorted, which puts a lease's local-terminal release before its replacement.
  defp once_released(sessions) do
    Enum.map_reduce(sessions, 0, fn session, repeats ->
      releases = session.ledger.releases
      {kept, _settled} = Enum.flat_map_reduce(releases, [], &repeat/2)

      {put_in(session.ledger.releases, kept), repeats + length(releases) - length(kept)}
    end)
  end

  defp repeat(
         {{_module, :release, [lease, :claim_audit_local_terminal]}, _arrivals} = release,
         settled
       ),
       do: {[release], [lease | settled]}

  defp repeat(
         {{_module, :release, [lease, :translated_or_replaced]}, _arrivals} = release,
         settled
       ) do
    case lease in settled do
      true -> {[], List.delete(settled, lease)}
      false -> {[release], settled}
    end
  end

  defp repeat(release, settled), do: {[release], settled}

  defp repeat_shown(label, identity, 0, false) when label in @repeated_release do
    if match?({_, _, "eth_getBalance", _}, identity),
      do: ["RULING 8 #{label}\n  base released no locally settled original twice"],
      else: []
  end

  defp repeat_shown(_label, _identity, _repeats, _self?), do: []

  defp erase(session),
    do: %{session | ledger: session.ledger |> peerless(false) |> releases_apart()}

  # A test records as many background head polls as fit its run, each of the kinds the other run
  # recorded.
  defp background_poll?({:system, caller, "eth_blockNumber", _request}),
    do: caller in ["block-sync", "backfill"]

  defp background_poll?(_identity), do: false

  defp nested?(a, b), do: a -- b == [] or b -- a == []

  # Within a head reference, which instance it names. A head scope's instances and observers
  # and a budget's dispatched channels are sets the recording keeps sorted by raw identifier,
  # which hashes a fixture's URL and so its port; they are compared sorted by name.
  defp peerless({:struct, Lasso.Observations.HeadScope, fields}, inside?),
    do: {:struct, Lasso.Observations.HeadScope, fields |> by_name() |> peerless(inside?)}

  defp peerless(map, inside?) when is_map(map),
    do:
      Map.new(map, fn
        {:instance_id, _id} when inside? -> {:instance_id, :peer}
        {:dispatched_channels, sent} -> {:dispatched_channels, Enum.sort(sent)}
        {key, value} -> {key, peerless(value, inside? or key == :reference)}
      end)

  defp peerless(list, inside?) when is_list(list), do: Enum.map(list, &peerless(&1, inside?))

  defp peerless(tuple, inside?) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> peerless(inside?) |> List.to_tuple()

  defp peerless(term, _inside?), do: term

  defp by_name(%{scope_id: id, cache_key: key} = scope),
    do: %{
      scope
      | instance_ids: Enum.sort(scope.instance_ids),
        observer_ids: Enum.sort(scope.observer_ids),
        scope_id: sorted_members(id),
        cache_key: sorted_members(key)
    }

  defp sorted_members(id),
    do: Enum.reduce([3, 4], id, &put_elem(&2, &1, sorted_tuple(elem(&2, &1))))

  defp sorted_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.sort() |> List.to_tuple()

  # Lease releases taken out of the streams of the processes that made them.
  defp releases_apart(ledger) do
    {releases, streams} =
      Enum.reduce(ledger, {[], %{}}, fn {actor, events}, {releases, streams} ->
        case Enum.split_with(events, &release?/1) do
          {mine, []} -> {mine ++ releases, streams}
          {mine, rest} -> {mine ++ releases, Map.put(streams, actor, rest)}
        end
      end)

    Map.put(streams, :releases, Enum.sort(releases))
  end

  defp release?({{Lasso.Core.Transport.UpstreamAdmission, :release, _args}, _arrivals}),
    do: true

  defp release?(_event), do: false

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
