defmodule Lasso.Core.Support.ConfiguredValues do
  @moduledoc """
  The configured provider values that error replies, error detail log lines and connect failure
  telemetry carry as `<redacted>`. The catalog and transports list them once; the request pipeline
  replaces them after classification and learning have read the original error.
  """

  alias Lasso.Providers.ProviderHeaders
  alias LassoCore.Classify

  # Process state keeps its values wrapped, so a stacktrace or crash report that inspects the
  # state shows none of them.
  @derive {Inspect, except: [:values]}
  defstruct values: []

  @type t :: %__MODULE__{values: [String.t()]}

  @placeholder "<redacted>"
  @unprintable "<unprintable>"
  @plain_word ~r/^[A-Za-z]{1,15}(?:[-_.][A-Za-z]{1,15})*$/
  @hex ~r/^0x[0-9a-fA-F]*$/
  @address ~r/^0x[0-9a-fA-F]{40}$/
  @hex_digits ~r/^(?:0[xX])?[0-9a-fA-F]+$/
  @percent_escape ~r/%[0-9a-fA-F]{2}/

  @doc """
  Lists `provider`'s values: key, URL user and password, the Basic credential made from them,
  query and header values of 8 or more characters, and path segments of 16 or more that are not
  a plain word such as a network name: letters in parts of at most 15 between `-`, `_` or `.`.
  """
  @spec of(map()) :: [String.t()]
  def of(provider) when is_map(provider) do
    uris =
      for key <- [:url, :ws_url],
          url <- [Map.get(provider, key)],
          is_binary(url),
          do: URI.parse(url)

    basic =
      for key <- [:url, :ws_url], do: elem(ProviderHeaders.split_url(Map.get(provider, key)), 1)

    headers =
      for {name, value} <- ProviderHeaders.identity_headers(provider) ++ List.flatten(basic),
          name not in ["accept", "content-type"],
          do: [value, credential(value)]

    userinfo =
      for %URI{userinfo: info} <- uris,
          is_binary(info),
          value <- String.split(info, ":", parts: 2),
          do: [value, decode(value, &URI.decode/1)]

    query =
      for %URI{query: query} <- uris,
          is_binary(query),
          pair <- String.split(query, "&"),
          [_name, value] <- [String.split(pair, "=", parts: 2)],
          do: [value, decode(value, &URI.decode_www_form/1)]

    path =
      for %URI{path: path} <- uris,
          is_binary(path),
          segment <- String.split(path, "/"),
          do: [segment, decode(segment, &URI.decode/1)]

    (Enum.filter(List.flatten(headers ++ userinfo ++ query), &(String.length(&1) >= 8)) ++
       Enum.filter(List.flatten(path), &(String.length(&1) >= 16 and not (&1 =~ @plain_word))))
    |> Enum.uniq()
  end

  @doc """
  The values of `of/1` that `provider` names as credentials: its key, `auth_headers`, any
  `authorization` header, and its URL password, or URL user when it has no password.
  """
  @spec credentials(map()) :: [String.t()]
  def credentials(provider) when is_map(provider) do
    urls = for key <- [:url, :ws_url], do: Map.get(provider, key)
    explicit = provider |> Map.drop([:headers, "headers"]) |> ProviderHeaders.identity_headers()

    authorization =
      for {"authorization", _value} = header <-
            ProviderHeaders.identity_headers(provider) ++
              Enum.flat_map(urls, &elem(ProviderHeaders.split_url(&1), 1)),
          do: header

    headers =
      for {name, value} <- explicit ++ authorization,
          name not in ["accept", "content-type"],
          do: [value, credential(value)]

    userinfo =
      for url <- urls,
          is_binary(url),
          %URI{userinfo: info} when is_binary(info) <- [URI.parse(url)],
          value = info |> String.split(":", parts: 2) |> Enum.reject(&(&1 == "")) |> List.last(),
          do: [value, decode(value, &URI.decode/1)]

    (headers ++ userinfo)
    |> List.flatten()
    |> Enum.filter(&(String.length(&1) >= 8))
    |> Enum.uniq()
  end

  @doc "Wraps `values` for process state; inspecting the result shows none of them."
  @spec hide([String.t()]) :: t()
  def hide(values) when is_list(values), do: %__MODULE__{values: values}

  @doc """
  Replaces `values` in a JSON-RPC error's message and data. Hex data on an execution
  revert stays decodable: each byte of a value it echoes becomes `*` (`2a`), so its
  length and every other byte stay. The value is found as text of 8 or more
  characters, or as 16 or more hex digits. A plain word is covered only when it is
  one of `credentials`.
  """
  @spec replace(map(), [String.t()] | t(), [String.t()]) :: map()
  def replace(error, values, credentials \\ [])

  def replace(error, %__MODULE__{values: values}, credentials),
    do: replace(error, values, credentials)

  def replace(error, [], _credentials), do: error

  def replace(error, values, credentials) do
    redact = redactor(values)
    message = redact_term(error.message, redact)

    data =
      if execution_revert?(error),
        do: mask_revert(error.data, values, credentials, redact),
        else: redact_term(error.data, redact)

    %{error | message: message, data: data}
  end

  defp execution_revert?(%{code: 3}), do: true
  defp execution_revert?(%{category: :execution_revert}), do: true

  defp execution_revert?(%{code: code, message: message, data: data}),
    do: Classify.categorize(code, message, data) == :execution_revert

  @doc """
  Replaces `values`, as given, percent-encoded (with escapes in any case) and with `/`
  escaped as `\\/`, in a string or
  printable charlist, or in those of a map, struct, list or tuple. Map keys stay as they are. A
  term it cannot walk becomes `"<unprintable>"`.
  """
  @spec mask(term(), [String.t()] | t()) :: term()
  def mask(value, %__MODULE__{values: values}), do: mask(value, values)
  def mask(value, []), do: value

  def mask(value, values) do
    text(value, redactor(values))
  catch
    _kind, _reason -> @unprintable
  end

  defp mask_revert(value, values, credentials, redact) do
    digits = values |> Enum.filter(&hex_key?/1) |> Enum.map(&String.replace_prefix(&1, "0x", ""))
    digits = matcher(digits)
    # A plain word that isn't a credential, such as a network name in a query, can be a
    # contract's own text.
    encoded = Enum.reject(values, &(&1 =~ @plain_word and &1 not in credentials))
    encoded = encoded |> forms() |> matcher()

    redact_term(value, fn string ->
      if string =~ @hex,
        do: string |> star_digits(digits) |> star_text(encoded),
        else: redact.(string)
    end)
  end

  defp redact_term(value, redact) do
    text(value, redact)
  catch
    _kind, _reason -> @unprintable
  end

  # Whether a value's digits can be told from ordinary revert data, such as an address, zero
  # padding or a small number.
  defp hex_key?(value) do
    String.replace_prefix(value, "0x", "") =~ ~r/^[0-9a-fA-F]{16,}$/ and
      not (value =~ @address) and not repetitive_hex?(value)
  end

  @doc """
  Whether `value` is hex of fewer than four distinct digits, which revert data can hold as
  padding or a number, so its digits are left as they are there.
  """
  @spec repetitive_hex?(String.t()) :: boolean()
  def repetitive_hex?(value) do
    digits = value |> String.replace_prefix("0x", "") |> String.downcase()

    digits =~ ~r/^[0-9a-f]+$/ and
      digits |> String.graphemes() |> Enum.uniq() |> length() < 4
  end

  defp star_digits(hex, pattern) do
    replace_matches(hex, pattern, fn length ->
      "2a" |> :binary.copy(div(length + 1, 2)) |> binary_part(0, length)
    end)
  end

  defp star_text(hex, {nil, nil}), do: hex

  defp star_text("0x" <> digits = hex, pattern) do
    with {:ok, bytes} <- Base.decode16(digits, case: :mixed),
         starred when starred != bytes <- replace_matches(bytes, pattern, &:binary.copy("*", &1)) do
      "0x" <> Base.encode16(starred, case: :lower)
    else
      _ -> hex
    end
  end

  defp forms(values) do
    forms = for v <- values, form <- [v, URI.encode(v), URI.encode_www_form(v)], do: form
    Enum.uniq(forms ++ Enum.map(forms, &String.replace(&1, "/", "\\/")))
  end

  @doc """
  Inspects `term` with `values` replaced, at most 5,000 bytes of each string, then cuts it to
  1,000 characters. A term it cannot inspect becomes `"<unprintable>"`.
  """
  @spec inspect_masked(term(), [String.t()] | t()) :: String.t()
  def inspect_masked(term, %__MODULE__{values: values}), do: inspect_masked(term, values)

  def inspect_masked(term, values) do
    preview = if values == [], do: term, else: redact_term(term, redactor(values, 5_000))
    text = preview |> inspect(limit: 20, printable_limit: 5_000) |> mask(values)
    if String.length(text) > 1_000, do: String.slice(text, 0, 1_000) <> "...", else: text
  catch
    _kind, _reason -> @unprintable
  end

  # Match literals, so long headers don't depend on a regex engine's pattern-size limit.
  # Normalize a search copy only. The byte offsets still refer to the original string.
  defp matcher(forms) do
    {hex, other} = Enum.split_with(forms, &(&1 =~ @hex_digits))
    {compile_literals(hex, &fold_hex/1), compile_literals(other, &fold_escapes/1)}
  end

  defp compile_literals([], _normalize), do: nil

  defp compile_literals(forms, normalize),
    do: forms |> Enum.map(normalize) |> Enum.uniq() |> :binary.compile_pattern()

  defp fold_hex(string), do: String.downcase(string, :ascii)

  defp fold_escapes(string) do
    if :binary.match(string, "%") == :nomatch,
      do: string,
      else: Regex.replace(@percent_escape, string, &String.downcase/1)
  end

  defp matches(_string, nil, _normalize), do: []
  defp matches(string, pattern, normalize), do: :binary.matches(normalize.(string), pattern)

  defp replace_matches(string, {hex, other}, replacement, limit \\ nil) do
    limit = limit || byte_size(string)

    spans =
      (matches(string, hex, &fold_hex/1) ++ matches(string, other, &fold_escapes/1))
      |> Enum.filter(fn {start, _length} -> start < limit end)

    case spans do
      [] ->
        binary_part(string, 0, limit)

      spans ->
        {parts, offset} =
          spans
          |> Enum.sort()
          |> Enum.reduce([], &join_overlaps/2)
          |> Enum.reverse()
          |> Enum.reduce({[], 0}, fn {start, length}, {parts, offset} ->
            {[parts, binary_part(string, offset, start - offset), replacement.(length)],
             start + length}
          end)

        tail_offset = min(offset, limit)
        IO.iodata_to_binary([parts, binary_part(string, tail_offset, limit - tail_offset)])
    end
  end

  defp join_overlaps({start, length}, [{prev, size} | rest]) when start < prev + size,
    do: [{prev, max(size, start + length - prev)} | rest]

  defp join_overlaps(span, spans), do: [span | spans]

  # A hex value, such as a hash or balance, has only values of 16 or more characters
  # replaced, such as a hex key it echoes; a shorter one could match by chance.
  defp redactor(values, preview_limit \\ nil) do
    forms = forms(values)
    all = matcher(forms)
    long = forms |> Enum.filter(&(byte_size(&1) >= 16)) |> matcher()
    longest = forms |> Enum.map(&byte_size/1) |> Enum.max(fn -> 0 end)
    replacement = fn _ -> @placeholder end

    fn string ->
      if preview_limit && byte_size(string) > preview_limit do
        # A credential starting before the cutoff must be fully searchable, but no
        # bytes beyond the cutoff can become visible after earlier redactions.
        search_size = min(byte_size(string), preview_limit + max(longest - 1, 0))
        preview = binary_part(string, 0, search_size)
        shortened = replace_matches(preview, all, replacement, preview_limit)

        case :unicode.characters_to_binary(shortened) do
          {:incomplete, whole, rest} ->
            following_size = min(3, byte_size(string) - preview_limit)
            following = binary_part(string, preview_limit, following_size)

            case rest <> following do
              <<_::utf8, _::binary>> -> whole
              _ -> shortened
            end

          _ ->
            shortened
        end
      else
        pattern = if string =~ @hex, do: long, else: all
        replace_matches(string, pattern, replacement)
      end
    end
  end

  # Applies `redact` to every string and printable charlist in a term.
  defp text(value, redact) when is_binary(value), do: redact.(value)

  defp text(map, redact) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, text(value, redact)} end)

  defp text(list, redact) when is_list(list) do
    if list != [] and List.ascii_printable?(list),
      do: list |> List.to_string() |> text(redact) |> String.to_charlist(),
      else: walk(list, redact)
  end

  defp text(tuple, redact) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> text(redact) |> List.to_tuple()

  defp text(%_{} = struct, redact),
    do:
      Enum.reduce(
        Map.from_struct(struct),
        struct,
        &Map.put(&2, elem(&1, 0), text(elem(&1, 1), redact))
      )

  defp text(other, _redact), do: other

  # Walks a list cell by cell, so an improper list's tail is replaced too.
  defp walk([head | tail], redact), do: [text(head, redact) | walk(tail, redact)]
  defp walk([], _redact), do: []
  defp walk(tail, redact), do: text(tail, redact)

  defp credential(value) do
    case String.split(value, " ", parts: 2) do
      [_scheme, credential] -> credential
      _ -> value
    end
  end

  defp decode(value, decoder) do
    decoder.(value)
  rescue
    ArgumentError -> value
  end
end
