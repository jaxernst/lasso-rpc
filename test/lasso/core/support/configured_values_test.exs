defmodule Lasso.Core.Support.ConfiguredValuesTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.JSONRPC.Error, as: JError

  @values [
    {"a query value of 7 characters stays", %{url: "https://rpc.example/v3?apikey=abc1234"}, []},
    {"a query value of 8 characters is listed raw and decoded",
     %{url: "https://rpc.example/v3?apikey=abc%2B1234&x=abcd12345"},
     ["abc%2B1234", "abc+1234", "abcd12345"]},
    {"a path segment of 15 characters stays", %{url: "https://rpc.example/v3/a1b2c3d4e5f6g7h"},
     []},
    {"a path segment of 16 characters is listed",
     %{url: "https://rpc.example/v3/a1b2c3d4e5f6g7h8"}, ["a1b2c3d4e5f6g7h8"]},
    {"a network name stays and a letters-only key of 22 characters is listed",
     %{url: "https://rpc.example/arbitrum-one-mainnet/vKqTzRmWbXcYhLpNsDfGjA"},
     ["vKqTzRmWbXcYhLpNsDfGjA"]},
    {"a network name of 16 or more characters stays",
     %{url: "https://rpc.example/arbitrum-one-mainnet/polygon_zkevm_cardona"}, []},
    {"the api key and its bearer header are listed",
     %{url: "https://rpc.example", api_key: "k1y2z3w4v5"}, ["Bearer k1y2z3w4v5", "k1y2z3w4v5"]},
    {"header values of 8 or more characters are listed",
     %{
       url: "https://rpc.example",
       headers: %{"x-a" => "short7c"},
       auth_headers: %{"x-b" => "h1h2h3h4"}
     }, ["h1h2h3h4"]},
    {"a URL password of 7 characters stays and its Basic credential is listed",
     %{url: "https://user:p4ssw0r@rpc.example"}, ["Basic dXNlcjpwNHNzdzBy", "dXNlcjpwNHNzdzBy"]},
    {"a URL password of 8 characters is listed", %{url: "https://user:p4ssw0rd@rpc.example"},
     ["p4ssw0rd", "Basic dXNlcjpwNHNzdzByZA==", "dXNlcjpwNHNzdzByZA=="]},
    {"a URL user of 8 characters is listed with an empty password",
     %{url: "https://k1k2k3k4k5:@rpc.example"},
     ["k1k2k3k4k5", "Basic azFrMmszazRrNTo=", "azFrMmszazRrNTo="]},
    {"a URL user of 8 characters is listed without a password",
     %{url: "https://k1k2k3k4k5@rpc.example"},
     ["k1k2k3k4k5", "Basic azFrMmszazRrNTo=", "azFrMmszazRrNTo="]},
    {"the accept and content-type headers stay",
     %{
       url: "https://rpc.example",
       headers: [
         {"content-type", "application/json"},
         {"accept", "application/json"},
         {"x-a", "h1h2h3h4"}
       ]
     }, ["h1h2h3h4"]},
    {"the WebSocket URL is read too",
     %{url: "https://rpc.example", ws_url: "wss://rpc.example/ws/w1w2w3w4w5w6w7w8"},
     ["w1w2w3w4w5w6w7w8"]}
  ]

  for {name, provider, expected} <- @values do
    test "of/1: #{name}" do
      assert Enum.sort(ConfiguredValues.of(unquote(Macro.escape(provider)))) ==
               Enum.sort(unquote(expected))
    end
  end

  @replies [
    {"message and nested data",
     JError.new(-32_000, "bad key k1k2k3k4k5 and k1k2k3k4k5x",
       data: %{"a" => ["k1k2k3k4k5"], "b" => 1}
     ), {"bad key <redacted> and <redacted>", %{"a" => ["<redacted>"], "b" => 1}}},
    {"code 3 data that is not hex",
     JError.new(3, "reverted k1k2k3k4k5", data: %{"detail" => "bad k1k2k3k4k5"}),
     {"reverted <redacted>", %{"detail" => "bad <redacted>"}}},
    {"a hex string", JError.new(-32_000, "0xabcdef0123", data: %{"raw" => "0xabcdef0123"}),
     {"0xabcdef0123", %{"raw" => "0xabcdef0123"}}}
  ]

  for {name, error, {message, data}} <- @replies do
    test "replace/2: #{name}" do
      error =
        ConfiguredValues.replace(unquote(Macro.escape(error)), [
          "k1k2k3k4k5",
          "k1k2k3k4k5x",
          "abcdef0123"
        ])

      assert {error.message, error.data} == {unquote(message), unquote(Macro.escape(data))}
    end
  end

  @hex_key "5eed0123456789ab5eed0123456789ab"

  for {name, value, sent, returned} <- [
        {"text", "k1k2k3k4k5", "bad key k1k2k3k4k5!", "bad key **********!"},
        {"percent-encoded text", "plant/k1k2k3", "at plant%2fk1k2k3!", "at **************!"},
        {"a hex key as text in upper case", @hex_key, "key " <> String.upcase(@hex_key),
         "key " <> String.duplicate("*", 32)}
      ] do
    test "replace/2 covers #{name} in a revert reason, which still decodes" do
      error = JError.new(3, "execution reverted", data: revert(unquote(sent)))

      assert ConfiguredValues.replace(error, [unquote(value)]).data == revert(unquote(returned))
    end
  end

  test "replace/3 keeps errors readable with a 6000-character authorization value" do
    key = Base.encode64(:binary.copy("synthetic", 500))
    assert byte_size(key) == 6_000
    provider = %{auth_headers: %{"authorization" => "Bearer " <> key}}
    values = ConfiguredValues.of(provider)
    credentials = ConfiguredValues.credentials(provider)
    ordinary = JError.new(3, "execution reverted", data: "0xCAFE0001")
    assert ConfiguredValues.replace(ordinary, values, credentials) == ordinary

    echoed = JError.new(3, "echo: " <> key, data: revert("echo: " <> key))
    masked = ConfiguredValues.replace(echoed, values, credentials)
    assert masked.message == "echo: <redacted>"
    assert masked.data == revert("echo: " <> :binary.copy("*", 6_000))
  end

  test "replace/3 keeps a non-code-3 revert decodable when it echoes a key" do
    key = "dummy-auth-word"
    data = revert("bad key " <> key) <> @hex_key
    error = JError.new(-32_000, "upstream error", data: %{"data" => data})
    masked = ConfiguredValues.replace(error, [key, @hex_key], [key])

    assert masked.code == -32_000
    assert masked.data == %{"data" => revert("bad key ***************") <> :binary.copy("2a", 16)}
  end

  test "replace/2 covers a hex key's digits in revert data at the same length" do
    covered = String.duplicate("2a", 16)

    for value <- [@hex_key, "0x" <> @hex_key], echo <- [@hex_key, String.upcase(@hex_key)] do
      error = JError.new(3, "execution reverted", data: %{"data" => "0xABCDEF01" <> echo <> "Ff"})

      assert ConfiguredValues.replace(error, [value]).data ==
               %{"data" => "0xABCDEF01" <> covered <> "Ff"}
    end

    odd = JError.new(3, "execution reverted", data: "0xa" <> @hex_key)
    assert ConfiguredValues.replace(odd, [@hex_key]).data == "0xa" <> covered
  end

  test "replace/3 covers a plain word in a revert reason only when it is a credential" do
    provider = %{
      url: "https://rpc.example/v3?network=ethereum",
      headers: %{"x-network" => "optimism"},
      auth_headers: %{"x-api-key" => "dummy-word"}
    }

    error = JError.new(3, "execution reverted", data: revert("dummy-word on ethereum, optimism"))
    values = ConfiguredValues.of(provider)

    assert ConfiguredValues.replace(error, values, ConfiguredValues.credentials(provider)).data ==
             revert("********** on ethereum, optimism")

    assert ConfiguredValues.replace(error, values).data == error.data
  end

  for {name, provider, expected} <- [
        {"the api key", %{api_key: "dummyword"}, ["Bearer dummyword", "dummyword"]},
        {"an authorization header", %{headers: %{"Authorization" => "Bearer dummyword"}},
         ["Bearer dummyword", "dummyword"]},
        {"a URL password without its user", %{url: "https://username:dummyword@rpc.example"},
         ["dummyword", "Basic dXNlcm5hbWU6ZHVtbXl3b3Jk", "dXNlcm5hbWU6ZHVtbXl3b3Jk"]},
        {"a URL user with an empty password", %{url: "https://dummyword:@rpc.example"},
         ["dummyword", "Basic ZHVtbXl3b3JkOg==", "ZHVtbXl3b3JkOg=="]},
        {"only the header of an empty URL user and password", %{url: "http://:@rpc.example"},
         ["Basic Og=="]},
        {"nothing of an empty URL user", %{url: "http://@rpc.example"}, []},
        {"no path, query or other header",
         %{
           url: "https://rpc.example/a1b2c3d4e5f6g7h8?x=abcd1234",
           headers: %{"x-a" => "h1h2h3h4"}
         }, []}
      ] do
    test "credentials/1 lists #{name}" do
      provider = unquote(Macro.escape(provider))
      credentials = ConfiguredValues.credentials(provider)

      assert Enum.sort(credentials) == Enum.sort(unquote(expected))
      assert credentials -- ConfiguredValues.of(provider) == []
    end
  end

  test "replace/2 leaves ordinary revert data byte for byte" do
    address = "b0b0123456789abcdefb0b0123456789abcdef01"

    values = [
      "k1k2k3k4k5",
      @hex_key,
      # Values that ordinary revert data can hold by itself.
      "ethereum",
      "abcdef0123",
      String.duplicate("0", 32),
      "0x" <> address
    ]

    for data <- [
          nil,
          "0x",
          "0xABCDEF0123",
          "0xabc",
          revert("not on ethereum"),
          "0x4e487b71" <> String.pad_leading("11", 64, "0"),
          "0xCAFE0001" <> String.pad_leading(address, 64, "0")
        ] do
      error = JError.new(3, "execution reverted", data: data)
      assert ConfiguredValues.replace(error, values).data == data
    end
  end

  test "mask/2 replaces values in text and leaves it as it is with no values" do
    text = ~s(%{url: "https://rpc.example/v3?apikey=k1k2k3k4k5"})
    assert ConfiguredValues.mask(text, ["k1k2k3k4k5"]) =~ "apikey=<redacted>"
    assert ConfiguredValues.mask(text, []) == text
  end

  test "mask/2 replaces a value percent-encoded and with / escaped" do
    text = "a k+k%2Fk1k2k3 b k%20k/k1k2k3 c k k\\/k1k2k3 d k%20k\\/k1k2k3"

    assert ConfiguredValues.mask(text, ["k k/k1k2k3"]) ==
             "a <redacted> b <redacted> c <redacted> d <redacted>"
  end

  test "mask/2 replaces a value percent-encoded with lowercase escapes" do
    value = "plant/lower+key0123456789=="

    assert ConfiguredValues.mask("at plant%2flower%2bkey0123456789%3d%3d!", [value]) ==
             "at <redacted>!"
  end

  test "mask/2 replaces a hex key that a hex value echoes, and leaves other hex as it is" do
    key = "5eed5eed5eed5eed5eed5eed5eed5eed"
    hash = "0x" <> String.duplicate("ab", 32)

    assert ConfiguredValues.mask("0x" <> key, [key]) == "0x<redacted>"
    assert ConfiguredValues.mask("0xabcd" <> key <> "ef", [key]) == "0xabcd<redacted>ef"
    assert ConfiguredValues.mask(%{"data" => "0x" <> key}, [key]) == %{"data" => "0x<redacted>"}
    assert ConfiguredValues.mask(hash, [key]) == hash
    assert ConfiguredValues.mask("0x12abcdef34", ["abcdef34"]) == "0x12abcdef34"
  end

  test "mask/2 replaces a hex key echoed in upper or mixed case, and only a hex key" do
    key = "5eed5eed5eed5eed5eed5eed5eed5eed"
    upper = String.upcase(key)
    mixed = "5EeD5eEd5EED5eed5EeD5eEd5EED5eed"
    hash = "0x" <> String.duplicate("AB", 32)
    word = "plantLowerCaseKey0123456789"

    assert ConfiguredValues.mask("0x" <> upper, [key]) == "0x<redacted>"
    assert ConfiguredValues.mask("key " <> upper, [key]) == "key <redacted>"
    assert ConfiguredValues.mask("key 0X" <> upper, ["0x" <> key]) == "key <redacted>"
    assert ConfiguredValues.mask("key " <> mixed <> "!", [key]) == "key <redacted>!"
    assert ConfiguredValues.mask(hash, [key]) == hash
    assert ConfiguredValues.mask(String.upcase(word), [word]) == String.upcase(word)
  end

  test "mask/2 replaces a value percent-encoded with escapes in mixed case" do
    value = "plant/lower+key0123456789=="

    assert ConfiguredValues.mask("at plant%2flower%2Bkey0123456789%3D%3d!", [value]) ==
             "at <redacted>!"
  end

  test "mask/2 replaces values in the strings of a tuple and a struct" do
    assert ConfiguredValues.mask({:k, ["k1k2k3k4k5"]}, ["k1k2k3k4k5"]) == {:k, ["<redacted>"]}

    assert ConfiguredValues.mask(%URI{path: "/v3/k1k2k3k4k5"}, ["k1k2k3k4k5"]) ==
             %URI{path: "/v3/<redacted>"}
  end

  test "mask/2 walks an improper list, a struct with fields of its own and a deep term" do
    values = ["k1k2k3k4k5"]

    assert ConfiguredValues.mask(["a k1k2k3k4k5" | "b k1k2k3k4k5"], values) ==
             ["a <redacted>" | "b <redacted>"]

    assert ConfiguredValues.mask({~c"key k1k2k3k4k5", ["x", ~c"k1k2k3k4k5"]}, values) ==
             {~c"key <redacted>", ["x", ~c"<redacted>"]}

    odd = Map.put(%URI{path: ["/v3/" | "k1k2k3k4k5"]}, :extra, {:k, "k1k2k3k4k5"})

    masked = ConfiguredValues.mask(odd, values)
    assert masked.path == ["/v3/" | "<redacted>"]
    assert Map.fetch!(masked, :extra) == {:k, "<redacted>"}

    deep = Enum.reduce(1..5_000, "k1k2k3k4k5", &[{&1, %{"v" => &2}}])
    refute inspect(ConfiguredValues.mask(deep, values), limit: :infinity) =~ "k1k2k3k4k5"
    refute ConfiguredValues.inspect_masked(deep, values) =~ "k1k2k3k4k5"
  end

  test "inspect_masked covers a credential crossing the preview cutoff" do
    leading = String.duplicate("a-", 2_495)
    crossing = "dummy/credential"
    text = leading <> " next " <> crossing <> " outside the preview"

    assert ConfiguredValues.inspect_masked(text, [leading, crossing]) ==
             ~s("<redacted> next <redacted>")
  end

  test "inspect_masked preserves text and invalid binary rendering at the preview cutoff" do
    leading = String.duplicate("a-", 2_499)
    values = [leading]

    assert ConfiguredValues.inspect_masked(leading <> "aé next", values) ==
             ~s("<redacted>a")

    assert ConfiguredValues.inspect_masked(leading <> <<255, 97, 98>>, values) ==
             inspect(<<"<redacted>", 255, 97>>)

    assert ConfiguredValues.inspect_masked(leading <> <<97, 195, 32>>, values) ==
             inspect(<<"<redacted>a", 195>>)
  end

  test "mask/2 and inspect_masked/2 return <unprintable> instead of raising" do
    assert ConfiguredValues.mask("bad key k1k2k3k4k5", [:not_a_string]) == "<unprintable>"
    assert ConfiguredValues.inspect_masked({:k, "k1k2k3k4k5"}, [:not_a_string]) == "<unprintable>"

    assert ConfiguredValues.inspect_masked(["a " | "k1k2k3k4k5"], ["k1k2k3k4k5"]) ==
             ~s(["a " | "<redacted>"])
  end

  test "long and invalid UTF-8 values do not expose credentials" do
    invalid_utf8 = <<"plantKEY", 0xFF, 0xFE, "0123456789abcdef">>
    result = ConfiguredValues.mask("bad key " <> invalid_utf8, [invalid_utf8])
    assert result == "<unprintable>" or not String.contains?(result, invalid_utf8)

    long = String.duplicate("k1k2k3k4k5", 20_000)
    assert ConfiguredValues.mask("bad key " <> long, [long]) == "bad key <redacted>"
    assert ConfiguredValues.inspect_masked({:k, long}, [long]) == ~s({:k, "<redacted>"})
  end

  test "replace/2 with no values returns the error as it is" do
    error = JError.new(-32_000, "bad key k1k2k3k4k5")
    assert ConfiguredValues.replace(error, []) == error
  end

  # The ABI encoding of a Solidity `Error(string)` revert.
  defp revert(reason) do
    size = byte_size(reason)
    word = &(&1 |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(64, "0"))
    text = Base.encode16(reason, case: :lower)

    "0x08c379a0" <>
      word.(32) <> word.(size) <> String.pad_trailing(text, 64 * ceil(size / 32), "0")
  end
end
