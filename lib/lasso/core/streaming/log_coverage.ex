defmodule Lasso.Core.Streaming.LogCoverage do
  @moduledoc """
  Whether a replay source's `eth_getLogs` answer covers the newest blocks of its range.

  A source can hold a block before it can serve that block's logs, and one behind a load balancer
  can leave out a block in the middle. The blocks since recovery began, and at least the newest
  32, are therefore checked one by one. Older blocks are taken as answered.

  A header proves its own content by its hash, but not which block is at its height. So the newest
  header is read from the source, after the logs, and every older one must be its parent's by hash.
  Whoever sent an older header, and when, then makes no difference: it is read by number ahead of
  the check, and by hash where that one is missing or on another branch.

  Rows must name their height's header. A block without rows is empty when its bloom rules the
  filter out or its receipts root is the empty one. Otherwise its receipts must rebuild the
  header's receipts root, and are searched for a log the filter selects. An all-zero bloom proves
  nothing, since some chains leave it unset. `Lasso.RPC.LogProof` does the proving.

  What a check read is kept, in `Lasso.RPC.LogEvidence.Cache` for every replay and in `new/0`'s
  table for this one, so a check that failed on one read repeats that read and not the others.

  A provider with a request budget is asked only as the source, and only for headers that no other
  can stand in for: the newest, and one the others don't have. A read gets 3 seconds. The provider
  that failed a method last is asked for it last, so one that hangs or refuses can't use up the
  recovery. Each receipts reply is held only while it is compared, so at most four are held at once.

  A block without a proof has its logs read again from the source by hash. That is a consistency
  check: a row the answer lacks, or a source that doesn't have the block, counts against it, and an
  empty reply shows nothing.
  """

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.GapFiller
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.Quantity
  alias Lasso.RPC.{Channel, LogEvidence, LogProof, Selection}
  alias Lasso.RPC.LogEvidence.Cache

  @by_number "eth_getBlockByNumber"
  @by_hash "eth_getBlockByHash"
  @receipts "eth_getBlockReceipts"
  @newest_blocks 32
  @older_blocks 8
  @receipts_in_flight 4
  # Headers are started at a steady pace, not a number at a time, so a slow provider takes no
  # longer than its own delay and a fast one gets no burst.
  @header_spacing_ms 25
  @read_ms 3_000
  @share_poll_ms 20
  @longest_share_poll_ms 160
  @empty_receipts_root Base.decode16!(
                         "56E81F171BCC55A6FF8345E692C0F86E5B48E01B996CADC001622FB5E363B421"
                       )

  @typedoc """
  - `:covered`: every checked block is accounted for.
  - `:missing`: the answer lacks a log, or has the logs of another block at a height.
  - `:unfinished`: a block couldn't be read or proven this time.
  - `{:no_proof, reason}`: the answer agrees with everything that could be read, and at least one
    block has no proof.
  """
  @type result ::
          :covered
          | :missing
          | :unfinished
          | {:no_proof, no_proof()}
  @type no_proof :: :header | :receipts | :filter | :unsupported_method | :no_provider

  @doc "What the checks of one source remember from one to the next. Its owner is the caller."
  @spec new() :: :ets.table()
  def new, do: :ets.new(:log_coverage, [:public])

  @doc """
  Judges the answer `logs` to `filter` over `from_n..to_n`, which came from the plan's source.
  `lost_at` is when recovery began, in Unix seconds.
  """
  @spec check(
          GapFiller.Plan.t(),
          :ets.table(),
          map(),
          [map()],
          non_neg_integer(),
          non_neg_integer(),
          integer()
        ) :: result()
  def check(%GapFiller.Plan{} = plan, seen, filter, logs, from_n, to_n, lost_at) do
    case channels(plan, @by_number) do
      [] ->
        {:no_proof, :no_provider}

      by_number ->
        judge(%{
          plan: plan,
          seen: seen,
          filter: Map.take(filter, ["address", "topics"]),
          rows: Enum.group_by(logs, &quantity(&1["blockNumber"]), & &1["blockHash"]),
          by_number: by_number,
          by_hash: plan |> channels(@by_hash) |> and_source(plan.channel),
          receipts: channels(plan, @receipts),
          from_n: from_n,
          to_n: to_n,
          lost_at: lost_at,
          began_ms: now_ms()
        })
    end
  end

  # The newest blocks together, then a few at a time back to where recovery began.
  defp judge(check) do
    {newest, older} = Enum.split(check.to_n..check.from_n//-1, @newest_blocks)

    [newest | Enum.chunk_every(older, @older_blocks)]
    |> Enum.reduce_while({:covered, nil}, fn numbers, {result, child} ->
      {linked, last, ended} = link(check, numbers, child)

      case {combine(result, prove(check, linked)), ended} do
        {uncovered, _ended} when uncovered in [:missing, :unfinished] ->
          {:halt, {uncovered, last}}

        {result, :more} ->
          {:cont, {result, last}}

        {result, ended} ->
          {:halt, {combine(result, ended), last}}
      end
    end)
    |> elem(0)
  end

  defp combine(a, b) when :missing in [a, b], do: :missing
  defp combine(a, b) when :unfinished in [a, b], do: :unfinished
  defp combine(:covered, result), do: result
  defp combine(no_proof, _result), do: no_proof

  # The blocks of `numbers` that link to `child` and agree with their rows, newest first, the
  # oldest of them, and what ended them: `:more` when nothing did, `:covered` at a block from
  # before recovery began.
  defp link(check, numbers, child) do
    read = read_ahead(check, numbers)

    {linked, last, ended} =
      Enum.reduce_while(numbers, {[], child, :more}, fn number, {linked, child, _ended} ->
        with {:ok, header, proof} <- fit(check, read[number], child),
             rows = Map.get(check.rows, number, []),
             true <- Enum.all?(rows, &same_hash?(&1, header["hash"])) do
          linked = [{header, proof, rows != []} | linked]

          if number <= check.to_n - @newest_blocks + 1 and
               quantity(header["timestamp"]) < check.lost_at,
             do: {:halt, {linked, header, :covered}},
             else: {:cont, {linked, header, :more}}
        else
          # Rows of another block settle the answer, whatever the other blocks show.
          false -> {:halt, {[], child, :missing}}
          :failed -> {:halt, {linked, child, :unfinished}}
          {:no_proof, _reason} = no_proof -> {:halt, {linked, child, no_proof}}
        end
      end)

    {Enum.reverse(linked), last, ended}
  end

  defp read_ahead(check, numbers) do
    started_ms = now_ms()

    numbers
    |> Enum.with_index()
    |> Task.async_stream(
      fn {number, index} ->
        {number, numbered_header(check, number, started_ms + index * @header_spacing_ms)}
      end,
      max_concurrency: @newest_blocks,
      ordered: false,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, read} -> read end)
  end

  # The newest height's block is the source's to name, and only after it answered with the logs. A
  # header from before them can be of a block that has since been replaced, by one whose logs the
  # answer leaves out.
  defp numbered_header(%{to_n: number} = check, number, _at_ms) do
    source = check.plan.channel

    share(check, {:newest_header, number, source.instance_id}, check.began_ms, fn ->
      read_header(check, @by_number, number, [source])
    end)
  end

  defp numbered_header(check, number, at_ms) do
    share(check, {:header, number}, fn ->
      Process.sleep(max(at_ms - now_ms(), 0))
      read_header(check, @by_number, number, check.by_number)
    end)
  end

  # The header a height must have, by the hash its child names. The newest has no child, and names
  # its own.
  defp fit(check, {:ok, header, proof}, nil), do: settle(check, header["hash"], header, proof)

  defp fit(check, {:ok, header, proof}, child) do
    if same_hash?(header["hash"], child["parentHash"]),
      do: settle(check, child["parentHash"], header, proof),
      else: hashed_header(check, child["parentHash"])
  end

  defp fit(_check, unread, nil), do: unread
  defp fit(check, _unread, child), do: hashed_header(check, child["parentHash"])

  defp settle(_check, _hash, header, {:verified, _verified} = proof), do: {:ok, header, proof}

  defp settle(check, hash, header, _unverified) do
    if :ets.member(check.seen, :unverifiable),
      do: {:ok, header, {:no_proof, :header}},
      else: hashed_header(check, hash)
  end

  # A header has no proof when a provider other than the source returned it too and it didn't
  # verify there either, or when there is no other to ask. The source alone also settles it with a
  # field `LogProof` doesn't know, as the chain's own format has, where no header has verified yet
  # and no other provider answered. One that answers without the block speaks against it. Once
  # settled, one provider is asked for each older block. On a chain whose headers have verified
  # before, a wrong hash is a failed read. A field or layout `LogProof` doesn't know is not, since a
  # fork can bring one to every provider at once.
  defp hashed_header(check, hash) do
    found =
      share(check, {:header, hash}, fn -> read_header(check, @by_hash, hash, check.by_hash) end)

    with {:ok, header, {:unverified, reason, from, denied?}} <- found do
      source = check.plan.channel.instance_id
      alone? = Enum.all?(check.by_hash, &(&1.instance_id == source))
      verifiable? = Cache.verifiable?(check.plan.chain_id)

      cond do
        reason not in [:unknown_header_field, :unknown_header_layout] and verifiable? ->
          :failed

        alone? or Enum.any?(from, &(&1 != source)) or
            (reason == :unknown_header_field and not verifiable? and not denied?) ->
          :ets.insert(check.seen, {:unverifiable})
          {:ok, header, {:no_proof, :header}}

        true ->
          :failed
      end
    end
  end

  # By number, the first header returned. By hash, the first that verifies, or else the first
  # returned, with every provider that returned it and whether one answered without it. A provider
  # without the method shows nothing, and a source whose budget is spent has the only answer, so
  # that isn't waited for.
  defp read_header(check, method, id, channels) do
    param = if is_integer(id), do: Quantity.encode(id), else: id

    check
    |> in_order(channels, method)
    |> Enum.reduce_while(%{header: nil, from: [], refusals: []}, fn channel, found ->
      case read(check, channel, method, [param, false], &proven_header(&1, id)) do
        {:ok, {header, {:verified, verified}}} ->
          keep_header(check, channel, verified)
          {:halt, {:ok, header, {:verified, verified}}}

        {:ok, {header, {:unverified, _reason}}} when method == @by_number ->
          {:halt, {:ok, header, :unverified}}

        {:ok, {header, {:unverified, reason}}} ->
          from = [channel.instance_id | found.from]
          {:cont, %{found | header: found.header || {header, reason}, from: from}}

        refused ->
          {:cont, %{found | refusals: refusal(check, channel, method, refused) ++ found.refusals}}
      end
    end)
    |> case do
      {:ok, _header, _proof} = found ->
        found

      %{header: {header, reason}, from: from, refusals: refusals} ->
        {:ok, header, {:unverified, reason, from, :not_served in refusals}}

      %{refusals: refusals} ->
        if refusals == [] or :over_budget in refusals, do: {:no_proof, :header}, else: :failed
    end
  end

  defp refusal(
         _check,
         _channel,
         _method,
         {:error, %JError{data: %{reason: :upstream_request_budget_exhausted}}}
       ),
       do: [:over_budget]

  defp refusal(check, channel, method, refused) do
    failed(check, channel, method)

    case refused do
      {:ok, :not_served} -> [:not_served]
      {:error, error} -> if no_method?(error), do: [], else: [:failed]
    end
  end

  defp proven_header(%{"hash" => hash} = header, id) when is_binary(hash) do
    if (is_integer(id) and quantity(header["number"]) == id) or same_hash?(hash, id),
      do:
        {Map.drop(header, ["transactions", "uncles", "withdrawals"]),
         LogProof.verify_header(header)},
      else: :not_served
  end

  defp proven_header(_other, _id), do: :not_served

  defp keep_header(%{plan: %{chain_id: chain_id}}, channel, verified) do
    if is_nil(Cache.get(chain_id, verified.hash)),
      do: Cache.put_header(chain_id, verified, channel.instance_id)
  end

  # Judges linked blocks. One that fails doesn't stop the rest, so the next check has less to read,
  # but a missing log does.
  defp prove(check, linked) do
    linked
    |> Enum.reject(fn {_header, proof, rows?} ->
      rows? and match?({:verified, _verified}, proof)
    end)
    |> Task.async_stream(
      fn {header, proof, rows?} -> verdict(check, header, proof, rows?) end,
      max_concurrency: @receipts_in_flight,
      timeout: :infinity
    )
    |> Enum.reduce_while(:covered, fn
      {:ok, :missing}, _result -> {:halt, :missing}
      {:ok, :failed}, result -> {:cont, combine(result, :unfinished)}
      {:ok, verdict}, result -> {:cont, combine(result, verdict)}
    end)
  end

  defp verdict(_check, _header, no_proof, true), do: no_proof

  defp verdict(check, header, proof, false) do
    case :ets.lookup(check.seen, {:block, header["hash"]}) do
      [{_block, verdict}] ->
        verdict

      [] ->
        verdict = proof |> prove_empty(check, header) |> reread(check, header)

        if verdict not in [:missing, :failed],
          do: :ets.insert(check.seen, {{:block, header["hash"]}, verdict})

        verdict
    end
  end

  defp prove_empty({:verified, %{receipts_root: @empty_receipts_root}}, _check, _header),
    do: :covered

  defp prove_empty({:verified, verified}, check, header) do
    case bloom(verified, check.filter) do
      :ruled_out ->
        :covered

      :possible ->
        with {:ok, block} <- proven_block(verified, check, header) do
          if LassoCore.LogProof.selects?(block, check.filter), do: :missing, else: :covered
        end

      {:unverified, _reason} ->
        {:no_proof, :filter}
    end
  end

  defp prove_empty(no_proof, _check, _header), do: no_proof

  defp bloom(%{bloom: <<0::2048>>} = verified, filter) do
    with :ruled_out <- LogProof.bloom(verified, filter), do: :possible
  end

  defp bloom(verified, filter), do: LogProof.bloom(verified, filter)

  # The cache holds a proven block by its hash, so what a shared read passes on is only whether
  # there is one.
  defp proven_block(verified, check, header) do
    with :none <- cached_block(verified, check),
         :proven <-
           share(check, {:receipts, verified.hash}, fn -> prove_block(check, header) end),
         :none <- cached_block(verified, check),
         do: read_block(check, header)
  end

  defp cached_block(verified, check) do
    case Cache.get(check.plan.chain_id, verified.hash) do
      {:verified, block, _source} -> {:ok, block}
      _header_or_nothing -> :none
    end
  end

  defp prove_block(check, header) do
    with {:ok, _block} <- read_block(check, header), do: :proven
  end

  defp read_block(check, header) do
    check
    |> in_order(check.receipts, @receipts)
    |> Enum.reduce_while({:no_proof, :unsupported_method}, fn channel, result ->
      case {read_receipts(check, channel, header), result} do
        {:no_method, result} ->
          failed(check, channel, @receipts)
          {:cont, result}

        {:unknown_layout, {:no_proof, _reason}} ->
          {:cont, {:no_proof, :receipts}}

        {{:ok, _block} = proven, _result} ->
          {:halt, proven}

        _failed ->
          failed(check, channel, @receipts)
          {:cont, :failed}
      end
    end)
  end

  defp read_receipts(check, channel, header) do
    prove = &if(&1, do: LogProof.verify_block(header, &1), else: :not_served)

    case read(check, channel, @receipts, [header["hash"]], prove) do
      {:ok, {:verified, block} = verified} ->
        Cache.put_block(check.plan.chain_id, verified, channel.instance_id)
        {:ok, block}

      {:ok, {:unverified, reason}}
      when reason in [:unknown_receipt_type, :unknown_receipt_layout] ->
        :unknown_layout

      {:error, error} ->
        if no_method?(error), do: :no_method, else: :failed

      _unproven ->
        :failed
    end
  end

  # Other refusals, such as one for a plan or for old blocks, say nothing about the method.
  defp no_method?(%JError{category: :method_not_found}), do: true
  defp no_method?(%JError{category: :capability_violation, original_code: -32_004}), do: true
  defp no_method?(_error), do: false

  defp reread({:no_proof, _reason} = no_proof, %{plan: plan} = check, header) do
    by_hash = [Map.put(check.filter, "blockHash", header["hash"])]

    with true <- LogEvidence.usable?(plan.channel, ["eth_getLogs"]),
         reply = read(check, plan.channel, "eth_getLogs", by_hash, & &1),
         true <- contradicts?(reply) do
      :missing
    else
      _agrees_or_unread -> no_proof
    end
  end

  defp reread(settled, _check, _header), do: settled

  defp contradicts?({:ok, [_ | _]}), do: true
  defp contradicts?({:error, %JError{category: :block_not_available}}), do: true
  defp contradicts?(_empty_or_refused), do: false

  # Streams that lose a provider together check the same blocks, so the replays of one profile
  # share a read: one claims it and the others wait for what it ends with. A claim ends with the
  # process that holds it, so when a reader dies the next one reads. A block that was found counts
  # whenever it was read, since a hash settles it, and anything else only when it ended while this
  # replay waited. With `since_ms`, only a read that began after it counts.
  # A waiting replay only looks, since a claim that fails still writes to the registry.
  defp share(check, block, since_ms \\ nil, read) do
    key = {check.plan.profile, block}
    asked_ms = now_ms()

    counts? = fn {began_ms, ended_ms, result} ->
      if since_ms,
        do: began_ms >= since_ms,
        else: ended_ms >= asked_ms or found?(result)
    end

    wait_or_read(check.plan.chain_id, key, counts?, read, @share_poll_ms)
  end

  # Another provider can still verify a block that none has verified by hash.
  defp found?({:ok, _header, {:unverified, _reason, _from, _denied?}}), do: false
  defp found?({:ok, _header, _proof}), do: true
  defp found?(result), do: result == :proven

  defp wait_or_read(chain_id, key, counts?, read, poll_ms) do
    claim = {__MODULE__, chain_id, key}

    with :none <- shared(chain_id, key, counts?),
         [] <- Registry.lookup(Lasso.Registry, claim),
         {:ok, _owner} <- Registry.register(Lasso.Registry, claim, nil) do
      try do
        read_once(chain_id, key, counts?, read)
      after
        Registry.unregister(Lasso.Registry, claim)
      end
    else
      {:ok, result} ->
        result

      _claimed ->
        Process.sleep(poll_ms)
        poll_ms = min(poll_ms * 2, @longest_share_poll_ms)
        wait_or_read(chain_id, key, counts?, read, poll_ms)
    end
  end

  # A reader that ended between the look and the claim has left its result.
  defp read_once(chain_id, key, counts?, read) do
    with :none <- shared(chain_id, key, counts?) do
      began_ms = now_ms()
      result = read.()
      Cache.put_read(chain_id, key, {began_ms, now_ms(), result})
      {:ok, result}
    end
    |> elem(1)
  end

  defp shared(chain_id, key, counts?) do
    with {:ok, {_began_ms, _ended_ms, result} = ended} <- Cache.get_read(chain_id, key),
         true <- counts?.(ended) do
      {:ok, result}
    else
      _none_or_old -> :none
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp read(%{plan: plan}, channel, method, params, consume) do
    until_us = System.monotonic_time(:microsecond) + @read_ms * 1_000
    plan = GapFiller.Plan.on(plan, channel)

    GapFiller.read(
      %{plan | deadline_us: min(plan.deadline_us, until_us)},
      method,
      params,
      consume
    )
  end

  defp failed(check, channel, method),
    do: :ets.insert(check.seen, {{channel.instance_id, method}, now_ms()})

  defp in_order(check, channels, method) do
    Enum.sort_by(channels, fn channel ->
      case :ets.lookup(check.seen, {channel.instance_id, method}) do
        [] -> {0, 0}
        [{_method, failed_ms}] -> {1, failed_ms}
      end
    end)
  end

  # The source first, then the profile's other providers. One is left out when it has a request
  # budget, or when its routes, its declaration or what Lasso learned from it say it doesn't serve
  # the method, never because it is failing now.
  defp channels(plan, method) do
    capture =
      plan.profile
      |> Selection.capture(plan.chain_id, ConfigStore.profile_admission(plan.profile))
      |> Selection.route_all([method])

    channels =
      for %{id: provider_id} <- Selection.providers(capture),
          {:ok, %Channel{} = channel} <- [Selection.channel(capture, provider_id, :http)],
          LogEvidence.usable?(channel, [method]),
          do: channel

    channels
    |> Enum.uniq_by(& &1.instance_id)
    |> Enum.sort_by(&(&1.instance_id != plan.channel.instance_id))
  end

  # Only the source is sure to have its own branch, so it is asked last where a budget kept it out.
  defp and_source(channels, source), do: Enum.uniq_by(channels ++ [source], & &1.instance_id)

  defp quantity(value) when is_binary(value) do
    case Quantity.decode(value) do
      {:ok, number} -> number
      _invalid -> -1
    end
  end

  defp quantity(_value), do: -1

  defp same_hash?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_hash?(_a, _b), do: false
end
