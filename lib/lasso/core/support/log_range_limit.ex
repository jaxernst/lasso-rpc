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
  A one-block or `blockHash` read has no narrower range. When Lasso's own response cap
  refuses one, the error asks for a narrower address or topics filter instead. An upstream's
  refusal of one is that upstream's capability error.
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
    "ranges over"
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
  @plan_span_patterns [
    "getlogs request exceeded max allowed range",
    "eth_getlogs requests with up to"
  ]
  # Range wordings that name a plan under codes other than -32600.
  @plan_wordings @plan_span_patterns ++
                   [
                     "eth_getlogs is limited to a",
                     "free plan",
                     "free tier"
                   ]
  @history_words ["history", "historical", "retain", "prune"]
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
    wording = if not local?, do: provider_range_wording(error, opts[:request_origin])
    single_block? = (local? or wording != nil) and single_block?(opts)

    cond do
      wording && single_block? ->
        one_block_refusal(error, wording, opts)

      local? or wording ->
        cap = max_block_range(wording)
        hint = wording |> suggested_range(params) |> within_cap(cap)
        kind = if local? or result_wording?(wording), do: :results, else: :span
        data = if local?, do: %{limit_fired: :response_volume}, else: %{}

        rendered =
          if single_block?,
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

  # Narrowing can't satisfy a refusal of one block, so another provider is tried. A plan's
  # refusal keeps its own code, message and data, which say more than Lasso could.
  defp one_block_refusal(error, wording, opts) do
    refusal =
      if plan_refusal?(error, wording) do
        error
      else
        %{
          JError.new(
            -32_006,
            "This provider cannot serve eth_getLogs for this block; history may not be retained",
            source: :lasso
          )
          | capacity_lease: error.capacity_lease
        }
      end

    {:capability_refusal,
     %{
       refusal
       | category: :capability_violation,
         retriable?: true,
         breaker_penalty?: false,
         provider_id: error.provider_id || Keyword.get(opts, :provider_id),
         transport: error.transport || Keyword.get(opts, :transport)
     }}
  end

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

  defp hint_suffix({from, to}),
    do: " Try with this block range [#{hex(from)}, #{hex(to)}]"

  defp hint_suffix(nil), do: ""

  # A cap counts only when it is narrower than the request, measured as `toBlock - fromBlock`
  # like `max_block_range`, so a client that follows it never sends the same range again.
  defp narrower_cap(cap, [%{"fromBlock" => from, "toBlock" => to}]) when is_integer(cap) do
    with {:ok, from} <- numeric_block(from),
         {:ok, to} <- numeric_block(to),
         true <- cap < to - from do
      cap
    else
      _ -> nil
    end
  end

  defp narrower_cap(_cap, _params), do: nil

  # An upstream suggestion counts only when it starts at the request's fromBlock and ends
  # before its toBlock.
  defp suggested_range(message, [%{"fromBlock" => from, "toBlock" => to}])
       when is_binary(message) do
    with {:ok, from} <- numeric_block(from),
         {:ok, to} <- numeric_block(to),
         {^from, suggested_to} <- range_hint(message),
         true <- from <= suggested_to and suggested_to < to do
      {from, suggested_to}
    else
      _ -> nil
    end
  end

  defp suggested_range(_message, _params), do: nil

  # A suggestion wider than the cap beside it is dropped, so the message never contradicts itself.
  defp within_cap({from, to}, cap) when is_integer(cap) and to - from > cap, do: nil
  defp within_cap(hint, _cap), do: hint

  # Refusal wordings that state a cap, in precedence order. Each captures the number. A number
  # of blocks counts both ends, so it allows a span one lower.
  defp stated_cap_patterns,
    do: [
      {~r/\brange \d[\d,]* exceeds limit of\s+(\d[\d,]*)\b/i, :blocks},
      {~r/\bblock range greater than\s+(\d[\d,]*)\s+max\b/i, :span},
      {~r/\beth_getlogs is limited to\s+(\d[\d,]*)\s+block range\b/i, :span},
      {~r/\bquery spans\s+\d[\d,]*\s+blocks(?:\s+\([^()\r\n]*\))?,\s*but only\s+(\d[\d,]*)\s+are allowed for this request\b/i,
       :blocks},
      {~r/\bmaximum allowed number of requested blocks is\s+(\d[\d,]*)\b/i, :blocks},
      {~r/\bblock range\b[^\r\n]*?\bmaximum allowed is\s+(\d[\d,]*)\s+blocks\b/i, :blocks}
    ]

  # Caps of a plan. "Limited to a N range" does not say how it counts, so it takes the lower
  # reading. "Ranges over N blocks are not supported on free plan" refuses only spans above N;
  # other endings give no cap.
  defp plan_cap_patterns,
    do: [
      {~r/\beth_getlogs is limited to\s+an?\s+(\d[\d,]*)\s+range\b/i, :blocks},
      {~r/\beth_getlogs requests with up to\s+(?:an?\s+)?(\d[\d,]*)\s+block range\b/i, :blocks},
      {~r/\branges over\s+(\d[\d,]*)\s+blocks are not supported on free plan\b/i, :span}
    ]

  defp cap_patterns,
    do:
      stated_cap_patterns() ++
        plan_cap_patterns() ++
        [
          {~r/max(?:imum)?(?: block range)?(?: is\s+|[:=\s]+)(\d[\d,]*)\s*blocks?\b(?! range)/i,
           :blocks},
          {~r/max(?:imum)? block range[: =]+(\d[\d,]*)/i, :span}
        ]

  # Suggested ranges in precedence order; a hex pair counts only after its lead-in.
  defp range_hints,
    do: [
      {~r/try with this block range \[\s*0x([0-9a-f]+)\s*,\s*0x([0-9a-f]+)\s*\]/i, 16},
      {~r/retry with the range ([0-9]+)-([0-9]+)/i, 10},
      {~r/this block range should work\s*:?\s*\[\s*0x([0-9a-f]+)\s*,\s*0x([0-9a-f]+)\s*\]/i, 16}
    ]

  defp range_hint(message) do
    Enum.find_value(range_hints(), fn {pattern, base} ->
      with [_, from, to] <- Regex.run(pattern, message),
           do: {String.to_integer(from, base), String.to_integer(to, base)}
    end)
  end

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
    with false <- String.contains?(String.downcase(message), @history_words),
         {position, unit} <- stated_number(message) do
      stated_span(message, position, unit)
    else
      _ -> nil
    end
  end

  defp max_block_range(_message), do: nil

  # The first matching wording decides, so a number of blocks that gives no cap is never
  # read again as a span.
  defp stated_number(message) do
    Enum.find_value(cap_patterns(), fn {pattern, unit} ->
      with [_, position] <- Regex.run(pattern, message, return: :index), do: {position, unit}
    end)
  end

  # A number that goes on in a form Lasso does not read, such as `10K`, `1.5M` or `10 000`,
  # gives no cap.
  defp stated_span(message, {start, length}, unit) do
    rest = binary_part(message, start + length, byte_size(message) - start - length)

    with false <-
           Regex.match?(
             ~r/^(?:[a-z_'\d]|[.,]\d|\s+\d|\s*(?:[kmb]|thousand|million|billion)\b)/i,
             rest
           ),
         {limit, ""} <-
           message |> binary_part(start, length) |> String.replace(",", "") |> Integer.parse(),
         span when span > 0 <- if(unit == :blocks, do: limit - 1, else: limit) do
      span
    else
      _ -> nil
    end
  end

  # Whether the request selects one block: an EIP-234 blockHash, equal endpoints, or endpoints
  # that resolve to the same height. It uses the same defaults and span calculation as
  # configured provider admission.
  defp single_block?(opts) do
    case Keyword.get(opts, :params) do
      [%{"blockHash" => hash}] when is_binary(hash) ->
        true

      [filter] when is_map(filter) ->
        from = Map.get(filter, "fromBlock", "latest")
        to = Map.get(filter, "toBlock", "latest")

        from == to or
          AdapterHelpers.compute_block_range(from, to, Keyword.get(opts, :context, %{})) ==
            {:ok, 0}

      _ ->
        false
    end
  end

  @doc """
  Whether an upstream plan restriction refuses an eth_getLogs block range that a gap fill
  splits.

  The pipeline returns such a refusal to a system read as the upstream's own error. A plan
  restriction without range wording, such as a method the plan excludes, does not qualify.
  Neither does `eth_getLogs is limited to`: its range can be so small that splitting would
  spend the recovery deadline another source needs.
  """
  @spec plan_range_refusal?(term()) :: boolean()
  def plan_range_refusal?(%JError{message: message} = error)
      when is_binary(message) do
    text = String.downcase(message)

    text |> String.slice(0, 4_096) |> String.contains?(["block range" | @patterns]) and
      plan_restriction?(%{error | message: String.replace(text, "eth_getlogs is limited to", "")})
  end

  def plan_range_refusal?(_reason), do: false

  defp plan_refusal?(error, wording),
    do: plan_restriction?(error) or String.contains?(String.downcase(wording), @plan_wordings)

  defp plan_restriction?(%JError{code: code, message: message, data: data}),
    do: ErrorClassification.invalid_request_plan_restriction?(code, message, data)

  defp local_response_too_large?(%JError{category: :local_capacity_rejection, data: data})
       when is_map(data) do
    Map.get(data, :reason) == :response_too_large or
      Map.get(data, "reason") == "response_too_large"
  end

  defp local_response_too_large?(_error), do: false

  defp provider_range_wording(%JError{category: category, message: message} = error, origin)
       when category in @provider_categories and is_binary(message) do
    text = String.slice(message, 0, 4_096)

    if not invalid_argument?(text) and range_refusal?(error, text, origin), do: text
  end

  defp provider_range_wording(_error, _origin), do: nil

  # A gap fill splits a translated refusal, so a system read keeps a plan's refusal as the
  # upstream's own error, and `plan_range_refusal?/1` decides whether to split it.
  defp range_refusal?(error, text, :system),
    do: not plan_restriction?(error) and range_wording?(text, @patterns, stated_cap_patterns())

  defp range_refusal?(_error, text, _origin) do
    range_wording?(
      text,
      @patterns ++ @plan_span_patterns,
      stated_cap_patterns() ++ plan_cap_patterns()
    )
  end

  defp range_wording?(text, wordings, caps) do
    String.contains?(String.downcase(text), wordings) or
      Enum.any?(caps, fn {pattern, _unit} -> Regex.match?(pattern, text) end)
  end

  defp result_wording?(text), do: String.contains?(String.downcase(text), @result_patterns)

  defp invalid_argument?(text),
    do: String.contains?(String.downcase(text), @argument_validation_patterns)
end
