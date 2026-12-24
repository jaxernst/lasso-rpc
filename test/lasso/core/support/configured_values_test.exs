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
    {"a URL password of 7 characters stays", %{url: "https://user:p4ssw0r@rpc.example"}, []},
    {"a URL password of 8 characters is listed", %{url: "https://user:p4ssw0rd@rpc.example"},
     ["p4ssw0rd"]},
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
    {"code 3 data", JError.new(3, "reverted k1k2k3k4k5", data: "0xk1k2k3k4k5"),
     {"reverted <redacted>", "0xk1k2k3k4k5"}},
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

  test "mask/2 replaces values in text and leaves it as it is with no values" do
    text = ~s(%{url: "https://rpc.example/v3?apikey=k1k2k3k4k5"})
    assert ConfiguredValues.mask(text, ["k1k2k3k4k5"]) =~ "apikey=<redacted>"
    assert ConfiguredValues.mask(text, []) == text
  end

  test "replace/2 with no values returns the error as it is" do
    error = JError.new(-32_000, "bad key k1k2k3k4k5")
    assert ConfiguredValues.replace(error, []) == error
  end
end
