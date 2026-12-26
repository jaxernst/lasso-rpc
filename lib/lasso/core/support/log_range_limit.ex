defmodule Lasso.Core.Support.LogRangeLimit do
  @moduledoc """
  Converts `eth_getLogs` range and result limits into one client action.

  Provider wording and local response envelopes vary. An upstream's own limit
  differs between upstreams, so the pipeline tries the remaining candidates first
  and returns this error only when none of them served the request. Lasso's local
  response cap applies to every upstream alike, so it is returned at once.

  The error is a non-retryable `-32005` whose message uses wording that client
  range splitters already match. It names a block range only when every
  candidate's declared cap refuses the request or an upstream stated the range
  while refusing it, and only when that range is narrower than the request, so
  following the advice never repeats the request.
  A one-block or `blockHash` read has no narrower range and is told to narrow its
  address or topics filter instead.
  """

  alias Lasso.Core.Support.ErrorClassification
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Providers.AdapterHelpers

  @span_message "Block range is too large: query exceeds max block range"
  @results_message "query exceeds max results: eth_getLogs response is too big for one request; reduce the block range"
  @narrow_message "eth_getLogs response is too big for this filter; narrow the address or topics"
  @provider_categories [:capability_violation, :invalid_params, :client_error]
  @span_patterns [
    "max block range",
    "maximum block range",
    "block range too large",
    "block range exceeded",
    "range too large",
    "range is too large",
    "ranges over",
    "getlogs request exceeded max allowed range",
    "eth_getlogs requests with up to",
    "query exceeds block range limit",
    "query block range exceeds server limit",
    "request exceeds the allowed range or size"
  ]
  @result_patterns [
    "query returned more than",
    "query exceeds max results",
    "logs matched by query exceeds limit of",
    "result set too large",
    "result limit exceeded",
    "too many results",
    "too many logs",
    "response too large",
    "response size exceeded"
  ]
  @patterns @span_patterns ++ @result_patterns
  # Wordings that name the answer's size as well as the range. On one block only the size can
  # be the cause, so they never read as missing history.
  @size_patterns ["request exceeds the allowed range or size"]
  @history_words ["history", "historical", "retain", "prune"]
  @block_tags ["earliest", "latest", "pending", "safe", "finalized"]
  @argument_validation_patterns [
    "invalid argument",
    "cannot unmarshal",
    "unable to decode",
    "invalid hex",
    "odd length hex",
    "hex string without 0x prefix",
    "invalid address",
    "wrong number of arguments",
    "missing value for required argument",
    "abi: cannot marshal"
  ]

  @spec translate(String.t(), term(), keyword()) ::
          {:ok, :upstream | :local, JError.t()}
          | :not_range_limit
          | {:capability_refusal, JError.t()}
  def translate(method, reason, opts \\ [])

  def translate("eth_getLogs", reason, opts) do
    error = JError.from(reason, opts)
    params = Keyword.get(opts, :params)
    local? = local_response_too_large?(error)
    wording = if not local?, do: provider_range_wording(error)

    cond do
      wording && within_known_span?(opts) && not size_wording?(wording) ->
        {:capability_refusal,
         JError.new(
           -32_006,
           "This provider cannot serve eth_getLogs for this block; history may not be retained",
           category: :capability_violation,
           retriable?: true,
           breaker_penalty?: false,
           provider_id: error.provider_id || Keyword.get(opts, :provider_id),
           source: :lasso,
           transport: error.transport || Keyword.get(opts, :transport),
           capacity_lease: error.capacity_lease
         )}

      local? or wording ->
        {cap, hint} = cap_and_hint(suggested_range(wording, params), max_block_range(wording))
        kind = if local? or result_wording?(wording), do: :results, else: :span
        data = if local?, do: %{limit_fired: :response_volume}, else: %{}

        rendered =
          if one_block?(params),
            do: narrow_filter(data),
            else: reduce_block_range(kind, narrower_cap(cap, params), hint, data)

        {:ok, if(local?, do: :local, else: :upstream),
         %{
           rendered
           | provider_id: error.provider_id || Keyword.get(opts, :provider_id),
             source: error.source,
             transport: error.transport || Keyword.get(opts, :transport)
         }}

      true ->
        :not_range_limit
    end
  end

  def translate(_method, _reason, _opts), do: :not_range_limit

  @doc "The range error for a block range that every candidate's declared cap refuses."
  @spec declared_refusal(non_neg_integer()) :: JError.t()
  def declared_refusal(cap),
    do: %{reduce_block_range(:span, cap, nil, %{}) | source: :lasso}

  defp reduce_block_range(kind, cap, hint, data) do
    JError.new(-32_005, base_message(kind, cap) <> hint_suffix(hint),
      data:
        Map.merge(data, %{
          reason: :log_range_too_large,
          action: :reduce_block_range,
          max_block_range: cap
        }),
      category: :log_range_limit,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  defp narrow_filter(data) do
    JError.new(-32_005, @narrow_message,
      data:
        Map.merge(data, %{
          reason: :log_range_too_large,
          action: :narrow_filter,
          next_action: "Narrow the eth_getLogs address or topics filter and retry."
        }),
      category: :log_range_limit,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  # Client splitters match these phrases: "query exceeds max block range N" carries the
  # cap, "Block range is too large" halves when no cap is known, and "query exceeds max
  # results" marks a result-size limit.
  defp base_message(:results, _cap), do: @results_message

  defp base_message(:span, cap) when is_integer(cap),
    do: "#{@span_message} #{cap} for this profile's providers; reduce the eth_getLogs block range"

  defp base_message(:span, _cap),
    do:
      "Block range is too large: query exceeds max results or max block range of this profile's providers; reduce the eth_getLogs block range"

  defp hint_suffix({from, to, _kind}),
    do: " Try with this block range [#{hex(from)}, #{hex(to)}]"

  defp hint_suffix(nil), do: ""

  # A cap of 0, a plan of one block, names no range a splitter can step by, so it is unknown.
  # A cap counts only when it is narrower than the request, measured as `toBlock - fromBlock`
  # like `max_block_range`, so a client that follows it never sends the same range again.
  defp narrower_cap(cap, [%{"fromBlock" => from, "toBlock" => to}]) when is_integer(cap) do
    with {:ok, from} <- numeric_block(from),
         {:ok, to} <- numeric_block(to),
         true <- cap > 0 and cap < to - from do
      cap
    else
      _ -> nil
    end
  end

  defp narrower_cap(_cap, _params), do: nil

  # Beside a stated cap, a suggested range in either form caps the span when it is the narrower,
  # and is dropped when it is wider, so the message never suggests a range its cap refuses.
  # Without a stated cap, only a decimal suggestion is a cap; a hex one only adds the suffix.
  defp cap_and_hint({from, to, _kind}, stated) when is_integer(stated) and stated < to - from,
    do: {stated, nil}

  defp cap_and_hint({from, to, _kind} = hint, stated) when is_integer(stated),
    do: {to - from, hint}

  defp cap_and_hint({from, to, :decimal} = hint, nil), do: {to - from, hint}
  defp cap_and_hint(hint, stated), do: {stated, hint}

  # A request names one block when its numeric endpoints are equal, when both endpoints are
  # the same block tag, or when it selects an EIP-234 blockHash. A missing or null endpoint is
  # "latest".
  defp one_block?([%{"blockHash" => _hash} = filter]),
    do: not Map.has_key?(filter, "fromBlock") and not Map.has_key?(filter, "toBlock")

  defp one_block?([filter]) when is_map(filter) do
    case {Map.get(filter, "fromBlock") || "latest", Map.get(filter, "toBlock") || "latest"} do
      {block, block} when is_binary(block) ->
        block in @block_tags or match?({:ok, _}, numeric_block(block))

      _ ->
        false
    end
  end

  defp one_block?(_params), do: false

  # An upstream suggestion counts only when it starts at the request's fromBlock and ends
  # before its toBlock.
  defp suggested_range(message, [%{"fromBlock" => from, "toBlock" => to}])
       when is_binary(message) do
    with {:ok, from} <- numeric_block(from),
         {:ok, to} <- numeric_block(to),
         {^from, suggested_to, kind} <- range_hint(message),
         true <- from <= suggested_to and suggested_to < to do
      {from, suggested_to, kind}
    else
      _ -> nil
    end
  end

  defp suggested_range(_message, _params), do: nil

  # Refusal wordings that state a block-span cap, in precedence order. Each captures the cap.
  defp stated_cap_patterns,
    do: [
      ~r/\brange [\d,]+ exceeds limit of\s+([\d,]+)\b/i,
      ~r/\bblock range greater than\s+([\d,]+)\s+max\b/i,
      ~r/\bblock range exceeds maximum\s+([\d,]+)\b/i,
      ~r/\bblock range exceeds server limit\b[^\r\n]*?:\s*([\d,]+)\b/i,
      ~r/\bquery spans\s+[\d,]+\s+blocks(?:\s+\([^()\r\n]*\))?,\s*but only\s+([\d,]+)\s+are allowed for this request\b/i,
      ~r/\bmaximum allowed number of requested blocks is\s+([\d,]+)\b/i,
      ~r/\bblock range\b[^\r\n]*?\bmaximum allowed is\s+([\d,]+)\s+blocks\b/i,
      ~r/\branges over\s+([\d,]+)\s+blocks\b/i
    ]

  # Small-plan wordings that state a width in blocks, counting both ends of the range: a
  # 10-block range has `toBlock - fromBlock` of 9.
  defp width_patterns,
    do: [
      ~r/\beth_getlogs is limited to\s+(?:an?\s+)?([\d,]+)\s+(?:block\s+)?range\b/i,
      ~r/\beth_getlogs requests with up to\s+(?:an?\s+)?([\d,]+)\s+block range\b/i
    ]

  defp cap_patterns,
    do:
      stated_cap_patterns() ++
        [
          ~r/max(?:imum)?(?: block range)?(?: is|:)?\s+([\d,]+)\s*blocks/i,
          ~r/max(?:imum)? block range[: =]+([\d,]+)/i
        ]

  # Suggested ranges in precedence order; a hex pair counts only after its lead-in.
  defp range_hints,
    do: [
      {~r/try with this block range \[\s*(0x[0-9a-f]+)\s*,\s*(0x[0-9a-f]+)\s*\]/i, :hex},
      {~r/retry with the range ([0-9]+)-([0-9]+)/i, :decimal},
      {~r/this block range should work\s*:?\s*\[\s*(0x[0-9a-f]+)\s*,\s*(0x[0-9a-f]+)\s*\]/i, :hex}
    ]

  defp range_hint(message) do
    Enum.find_value(range_hints(), fn {pattern, kind} ->
      with [_, from, to] <- Regex.run(pattern, message),
           {:ok, from} <- hint_block(from, kind),
           {:ok, to} <- hint_block(to, kind) do
        {from, to, kind}
      else
        _ -> nil
      end
    end)
  end

  defp hint_block(value, :hex), do: numeric_block(value)
  defp hint_block(value, :decimal), do: {:ok, String.to_integer(value)}

  defp numeric_block("0x" <> digits) do
    case Integer.parse(digits, 16) do
      {value, ""} when value >= 0 -> {:ok, value}
      _ -> :error
    end
  end

  defp numeric_block(_block), do: :error

  defp hex(value), do: "0x" <> (value |> Integer.to_string(16) |> String.downcase())

  # An explicit block-span ceiling stated in an upstream's refusal. A message that mentions
  # history, historical, retain or prune gives no cap, since its number is a history depth.
  defp max_block_range(message) when is_binary(message) do
    if not String.contains?(String.downcase(message), @history_words),
      do:
        Enum.find_value(width_patterns(), &width_limit(&1, message)) ||
          Enum.find_value(cap_patterns(), &stated_limit(&1, message))
  end

  defp max_block_range(_message), do: nil

  defp width_limit(pattern, message) do
    case stated_limit(pattern, message) do
      blocks when is_integer(blocks) -> blocks - 1
      nil -> nil
    end
  end

  # A number followed by a letter or a decimal fraction, such as `10K` or `1.5M`, states a
  # unit Lasso does not read, so it gives no cap.
  defp stated_limit(pattern, message) do
    with [_, {start, length}] <- Regex.run(pattern, message, return: :index),
         rest = binary_part(message, start + length, byte_size(message) - start - length),
         false <- Regex.match?(~r/^(?:[a-z]|\.\d)/i, rest),
         {limit, ""} when limit > 0 <-
           message |> binary_part(start, length) |> String.replace(",", "") |> Integer.parse() do
      limit
    else
      _ -> nil
    end
  end

  # Use the same span calculation as configured provider admission. Error text
  # cannot turn retained history (or another capability) into a request span cap.
  defp within_known_span?(opts) do
    case Keyword.get(opts, :params) do
      [%{"blockHash" => _hash}] ->
        true

      [filter] when is_map(filter) ->
        from = Map.get(filter, "fromBlock", "latest")
        to = Map.get(filter, "toBlock", "latest")
        context = Keyword.get(opts, :context, %{})

        case AdapterHelpers.compute_block_range(from, to, context) do
          {:ok, span} ->
            span == 0

          :error ->
            false
        end

      _ ->
        false
    end
  end

  @doc """
  Whether an upstream plan restriction refuses an eth_getLogs block range.

  A caller that reads an upstream directly and can narrow the range recognizes
  it here. A plan restriction without range wording, such as a method the plan
  excludes, does not qualify.
  """
  @spec plan_range_refusal?(term()) :: boolean()
  def plan_range_refusal?(%JError{code: code, message: message, data: data})
      when is_binary(message) do
    ErrorClassification.invalid_request_plan_restriction?(code, message, data) and
      message
      |> String.slice(0, 4_096)
      |> String.downcase()
      |> String.contains?(["block range" | @patterns])
  end

  def plan_range_refusal?(_reason), do: false

  defp local_response_too_large?(%JError{category: :local_capacity_rejection, data: data})
       when is_map(data) do
    Map.get(data, :reason) == :response_too_large or
      Map.get(data, "reason") == "response_too_large"
  end

  defp local_response_too_large?(_error), do: false

  # Some providers put the refusal in `data` beneath a generic message such as "invalid params",
  # so a string `data` is read when the message names no range and reports no argument error.
  defp provider_range_wording(%JError{category: category, message: message} = error)
       when category in @provider_categories and is_binary(message),
       do: range_text(message) || data_range_text(message, error.data)

  defp provider_range_wording(_error), do: nil

  # A stated cap outranks argument-validation wording: "invalid argument 0: block range exceeds
  # maximum 2000" refuses the span, while "invalid argument 0: hex string without 0x prefix" does not.
  defp range_text(text) when is_binary(text) do
    text = String.slice(text, 0, 4_096)

    if stated_cap?(text) or (not invalid_argument?(text) and range_wording?(text)),
      do: text
  end

  defp range_text(_text), do: nil

  defp data_range_text(message, data) do
    if not invalid_argument?(String.slice(message, 0, 4_096)), do: range_text(data)
  end

  defp size_wording?(text), do: String.contains?(String.downcase(text), @size_patterns)

  defp range_wording?(text) do
    lower = String.downcase(text)

    String.contains?(lower, @patterns) or stated_cap?(text)
  end

  defp stated_cap?(text),
    do: Enum.any?(stated_cap_patterns() ++ width_patterns(), &Regex.match?(&1, text))

  defp result_wording?(text), do: String.contains?(String.downcase(text), @result_patterns)

  defp invalid_argument?(text),
    do: String.contains?(String.downcase(text), @argument_validation_patterns)
end
