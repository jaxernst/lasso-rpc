defmodule Lasso.RPC.Selection.SiblingLastOperatorTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.Selection.SiblingLast

  @vectors [
    {"an HTTP URL alone", %{url: "https://rpc.example.org/k"}, {:host, "example.org"}},
    {"a WebSocket URL alone", %{ws_url: "wss://ws.example.org/k"}, {:host, "example.org"}},
    {"an http_url alone", %{http_url: "https://rpc.example.org"}, {:host, "example.org"}},
    {"two URLs of one host", %{url: "https://a.example.org", ws_url: "wss://b.example.org"},
     {:host, "example.org"}},
    {"two URLs of one vendor",
     %{url: "https://eth.g.alchemy.com/v2/k", ws_url: "wss://eth.ws.alchemy.com/v2/k"},
     {:vendor, :alchemy}},
    {"URLs of two hosts", %{url: "https://rpc.example.org", ws_url: "wss://ws.other.net"}, nil},
    {"a vendor and another host", %{url: "https://eth.g.alchemy.com", ws_url: "wss://alchemy.io"},
     nil},
    {"one dotless host on two ports", %{url: "http://localhost:1", ws_url: "ws://localhost:2"},
     nil},
    {"a WebSocket URL with no host", %{url: "https://rpc.example.org", ws_url: "not a url"}, nil},
    {"an HTTP URL with no host", %{url: "", ws_url: "wss://ws.example.org"}, nil},
    {"an http_url beside a URL of another host",
     %{url: "https://rpc.example.org", http_url: "https://rpc.other.net"}, nil},
    {"a WebSocket URL under a string key",
     %{"ws_url" => "wss://ws.other.net", url: "https://rpc.example.org"}, nil},
    {"no URL", %{}, nil}
  ]

  for {label, config, key} <- @vectors, transport <- [:http, :ws] do
    test "#{label} over #{transport}" do
      channel = %{
        template_provider_config: unquote(Macro.escape(config)),
        transport: unquote(transport)
      }

      assert SiblingLast.operator(channel) == unquote(Macro.escape(key))
    end
  end

  test "a channel without a provider config has no operator" do
    assert SiblingLast.operator(%{transport: :http}) == nil
  end
end
