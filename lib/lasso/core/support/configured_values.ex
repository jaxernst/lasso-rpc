defmodule Lasso.Core.Support.ConfiguredValues do
  @moduledoc """
  The configured provider values that error replies, error detail log lines and connect failure
  telemetry carry as `<redacted>`. The catalog and transports list them once; the request pipeline
  replaces them after classification and learning have read the original error.
  """

  alias Lasso.Providers.ProviderHeaders

  # Process state keeps its values wrapped, so a stacktrace or crash report that inspects the
  # state shows none of them.
  @derive {Inspect, except: [:values]}
  defstruct values: []

  @type t :: %__MODULE__{values: [String.t()]}

  @placeholder "<redacted>"
  @unprintable "<unprintable>"
  @plain_word ~r/^[A-Za-z]{1,15}(?:[-_.][A-Za-z]{1,15})*$/
  @hex ~r/^0x[0-9a-fA-F]*$/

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

  @doc "Wraps `values` for process state; inspecting the result shows none of them."
  @spec hide([String.t()]) :: t()
  def hide(values) when is_list(values), do: %__MODULE__{values: values}

  @doc "Replaces `values` in a JSON-RPC error's message and data."
  @spec replace(map(), [String.t()] | t()) :: map()
  def replace(%{code: 3} = error, values), do: %{error | message: mask(error.message, values)}

  def replace(error, values),
    do: %{error | message: mask(error.message, values), data: mask(error.data, values)}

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
    forms = for v <- values, form <- [v, URI.encode(v), URI.encode_www_form(v)], do: form
    forms = Enum.uniq(forms ++ Enum.map(forms, &String.replace(&1, "/", "\\/")))
    long = Enum.filter(forms, &(byte_size(&1) >= 16))
    text(value, {pattern(forms), pattern(long)})
  catch
    _kind, _reason -> @unprintable
  end

  @doc """
  Inspects `term` with `values` replaced, at most 5,000 bytes of each string, then cuts it to
  1,000 characters. A term it cannot inspect becomes `"<unprintable>"`.
  """
  @spec inspect_masked(term(), [String.t()] | t()) :: String.t()
  def inspect_masked(term, values) do
    text = term |> mask(values) |> inspect(limit: 20, printable_limit: 5_000) |> mask(values)
    if String.length(text) > 1_000, do: String.slice(text, 0, 1_000) <> "...", else: text
  catch
    _kind, _reason -> @unprintable
  end

  # One pattern of every form, longest first, whose percent escapes match in any case. A
  # hex form matches in any case too, since an upstream may echo a hex key in upper case.
  defp pattern([]), do: nil

  defp pattern(forms) do
    forms
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.map_join("|", fn form ->
      escaped =
        Regex.replace(~r/%([0-9A-Fa-f])([0-9A-Fa-f])/, Regex.escape(form), fn _, a, b ->
          "%[#{String.upcase(a)}#{String.downcase(a)}][#{String.upcase(b)}#{String.downcase(b)}]"
        end)

      if form =~ ~r/^[0-9a-fA-F]+$/, do: "(?i:#{escaped})", else: escaped
    end)
    |> Regex.compile!()
  end

  # A hex value, such as a hash, balance or revert data, has only values of 16 or more
  # characters replaced, such as a hex key it echoes; a shorter one could match by chance.
  defp text(value, {all, long}) when is_binary(value) do
    case if(value =~ @hex, do: long, else: all) do
      nil -> value
      pattern -> Regex.replace(pattern, value, @placeholder)
    end
  end

  defp text(map, values) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, text(value, values)} end)

  defp text(list, values) when is_list(list) do
    if list != [] and List.ascii_printable?(list),
      do: list |> List.to_string() |> text(values) |> String.to_charlist(),
      else: walk(list, values)
  end

  defp text(tuple, values) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> text(values) |> List.to_tuple()

  defp text(%_{} = struct, values),
    do:
      Enum.reduce(
        Map.from_struct(struct),
        struct,
        &Map.put(&2, elem(&1, 0), text(elem(&1, 1), values))
      )

  defp text(other, _values), do: other

  # Walks a list cell by cell, so an improper list's tail is replaced too.
  defp walk([head | tail], values), do: [text(head, values) | walk(tail, values)]
  defp walk([], _values), do: []
  defp walk(tail, values), do: text(tail, values)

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
