defmodule Lasso.RPC.LogGap do
  @moduledoc """
  Looks at a client's `eth_getLogs` answer beside the headers Lasso already holds, when the chain
  of the profile the request is routed under sets `verify_logs: light`. `LassoCore.LogGap` decides;
  this module looks up the headers, reads the answers and hashes.

  Where the answer has no row at one of the newest heights it covers, a header held there from
  `newHeads` can show that the filter matches nothing in that block, or that it may. Only then does
  the runner hold the answer and ask one provider of another operator for the same logs, within
  `Lasso.RPC.LogEvidence.wait_ms/0`. The second answer is served only under the rules of
  `LassoCore.LogGap.second/5`; the first is served in every other case. No header is ever fetched.
  """

  require Logger

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.RPC.{Channel, LogEvidence, LogProof, RequestContext}
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.Selection.SiblingLast
  alias LassoCore.{LogBloom, LogGap}

  @event [:lasso, :rpc, :log_gap]

  @typedoc "A question for a second provider, with what is needed to judge its answer."
  @type gap :: %{
          request: LogGap.request(),
          compiled: LogBloom.compiled(),
          held: [LogGap.header()],
          finding: LogGap.finding(),
          answer: Success.t(),
          asked_us: integer(),
          until_us: integer()
        }

  @doc """
  Whether to serve the walk's accepted answer, or to ask another provider about it first. The wait
  runs from the start of this look, so a slow one leaves less of it for the question, or none.
  """
  @spec first(map()) :: {:serve, LogGap.finding()} | {:ask, gap()}
  def first(%{
        ctx: %{params: [criteria | _]} = ctx,
        channel: %Channel{} = channel,
        attempt: %{decision: {:ok, %Success{} = answer}}
      }) do
    started_us = System.monotonic_time(:microsecond)

    with {:ok, span} <- LassoCore.LogProof.span(criteria),
         {:ok, present} <- silence(span, ctx.chain_id, answer),
         {:ok, compiled} <- LogProof.compile_bloom(criteria) do
      numbers = for {number, false} <- present, do: number
      held = ctx.chain_id |> at(numbers) |> headers(compiled, ctx.chain_id, provider_names(ctx))

      request = %{
        criteria: criteria,
        span: span,
        values: compiled.shortest,
        operator: SiblingLast.operator(channel)
      }

      present = for {number, true} <- present, into: %{}, do: {number, true}

      case LogGap.first(request, held, present) do
        {:serve, finding} ->
          {:serve, finding}

        {:ask, finding} ->
          {until_us, _short?} = LogEvidence.wait_until(ctx, started_us, 0)

          {:ask,
           %{
             request: request,
             compiled: compiled,
             held: held,
             finding: finding,
             answer: answer,
             asked_us: System.monotonic_time(:microsecond),
             until_us: until_us
           }}
      end
    else
      :answered -> {:serve, %{result: :not_needed, reason: nil, blocks: []}}
      {:unverified, reason} -> {:serve, unchecked(reason)}
    end
  rescue
    error ->
      Logger.warning("Log gap check failed: #{inspect(error.__struct__)}")
      {:serve, unchecked(:check_failed)}
  end

  def first(_walk), do: {:serve, unchecked(:malformed_filter)}

  @doc "Whether this provider's answer could settle the gap."
  @spec may_answer?(gap(), Channel.t()) :: boolean()
  def may_answer?(gap, channel),
    do: LogGap.may_answer?(gap.request, gap.finding, gap.held, SiblingLast.operator(channel))

  @doc """
  Which answer to serve once the walk holds the second one. The headers are looked up again, since
  the block may have been replaced while the second provider answered. Reading both answers is part
  of the wait: when it isn't done by the gap's `until_us`, the first is served.
  """
  @spec second(gap(), map()) :: {:first | :second, LogGap.finding()}
  def second(gap, %{ctx: ctx, channel: channel, attempt: %{decision: {:ok, %Success{} = answer}}}) do
    operator = SiblingLast.operator(channel)
    names = provider_names(ctx)
    chain_id = ctx.chain_id
    judge = fn -> judge(gap, answer, operator, chain_id, names) end

    case LogEvidence.capped(%{judge: judge}, gap.until_us) do
      %{judge: :unreadable} -> {:first, %{gap.finding | reason: :unreadable_answer}}
      %{judge: judged} -> judged
    end
  end

  def second(gap, _walk), do: {:first, %{gap.finding | reason: :unreadable_answer}}

  @doc """
  Counts a looked-at answer as `[:lasso, :rpc, :log_gap]`, once it is known which answer is served.
  `provider_id` gave the first answer, routed in `profile`, `asked` says whether a second provider
  was asked, and `wait_us` how long the first answer then waited.
  """
  @spec report(LogGap.finding(), map(), integer() | nil) :: :ok
  def report(%{result: result, reason: reason}, %{ctx: ctx, channel: channel}, asked_us) do
    wait_us = if asked_us, do: System.monotonic_time(:microsecond) - asked_us, else: 0

    :telemetry.execute(@event, %{count: 1, wait_us: wait_us}, %{
      profile: channel.profile,
      chain_id: ctx.chain_id,
      provider_id: channel.provider_id,
      result: result,
      reason: reason || :none,
      asked: asked_us != nil
    })
  end

  defp judge(gap, answer, operator, chain_id, names) do
    first = rows(gap.answer)
    second = rows(answer)
    held = at(chain_id, added_heights(first, second))
    answer = %{operator: operator, rows: second, carried: carried(second, held)}
    held = headers(held, gap.compiled, chain_id, names)
    LogGap.second(gap.request, gap.finding, held, first, answer)
  end

  defp unchecked(reason), do: %{result: :unchecked, reason: reason, blocks: []}

  # Which of the heights looked at the answer names, found without decoding it. A row spells its
  # block number as this quoted quantity. The same quantity under another key reads as a row too,
  # and leaves the height unquestioned.
  defp silence({:hash, hash} = span, chain_id, answer) do
    if Success.empty_array_result?(answer) do
      {:ok, for(n <- LogGap.looked(span, HeldHeaders.named(chain_id, hash)), do: {n, false})}
    else
      :answered
    end
  end

  defp silence(span, _chain_id, %{raw_bytes: raw} = answer) do
    empty? = Success.empty_array_result?(answer)

    present =
      for number <- LogGap.looked(span, []),
          do: {number, not empty? and :binary.match(raw, quoted(number)) != :nomatch}

    if Enum.all?(present, &elem(&1, 1)), do: :answered, else: {:ok, present}
  end

  defp quoted(number), do: ~s("0x) <> String.downcase(Integer.to_string(number, 16)) <> ~s(")

  defp at(chain_id, numbers), do: Enum.flat_map(numbers, &HeldHeaders.at(chain_id, &1))

  # Held headers as the core reads them. A header from an upstream outside the request's profile
  # counts, but its provider isn't named, and one that can be named comes first.
  defp headers(held, compiled, chain_id, names) do
    blocks =
      for {hash, header} <- Map.new(held, &{&1.hash, &1}), into: %{} do
        {hash,
         %{
           on_chain: HeldHeaders.on_chain?(chain_id, hash),
           bloom: match(header, compiled),
           fill: LogBloom.fill(header.bloom)
         }}
      end

    held
    |> Enum.map(fn %{hash: hash, number: number, instance_id: instance} ->
      Map.merge(blocks[hash], %{
        number: number,
        hash: hash,
        from: names[instance],
        operator: LogEvidence.instance_operator(instance)
      })
    end)
    |> Enum.sort_by(&is_nil(&1.from))
  end

  # A block with no receipts has an all-zero bloom, which alone would say nothing.
  defp match(header, compiled) do
    if LassoCore.LogProof.bloom(header, compiled) == :ruled_out,
      do: :no,
      else: LogBloom.match(compiled, header.bloom)
  end

  defp provider_names(%RequestContext{routing_capture: {:ok, _snapshot, plan}}),
    do: Map.new(plan.providers, &{&1.instance_id, &1.id})

  defp provider_names(_ctx), do: %{}

  # The proof's reading of each row drops some fields, so its object goes with it, in place of the
  # transaction hash.
  defp rows(answer) do
    with {:ok, decoded} <- LogEvidence.rows(answer),
         {:ok, rows} <- LassoCore.LogProof.rows(decoded) do
      Enum.zip_with(rows, decoded, &put_elem(&1, 3, &2))
    else
      _unread -> :unreadable
    end
  end

  defp added_heights(first, second) when is_list(first) and is_list(second) do
    present = MapSet.new(first, &elem(&1, 1))

    for {_key, number, _values, _object} <- second,
        number not in present,
        uniq: true,
        do: number
  end

  defp added_heights(_first, _second), do: []

  defp carried(rows, held) when is_list(rows) do
    blooms = Map.new(held, &{&1.hash, &1.bloom})

    for {{hash, _index} = key, _number, {_, _, address, topics, _, _}, _object} <- rows,
        bloom = blooms[hash],
        LogProof.carried?(bloom, [address | topics]),
        into: %{},
        do: {key, true}
  end

  defp carried(_unreadable, _held), do: %{}
end
