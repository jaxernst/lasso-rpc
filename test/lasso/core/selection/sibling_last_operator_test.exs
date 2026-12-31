defmodule Lasso.RPC.Selection.SiblingLastOperatorTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.Selection.SiblingLast

  @loopback {:ip, {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}}

  @vectors [
    {"an HTTP URL alone", %{url: "https://rpc.example.org/k"}, {:host, "example.org"}},
    {"a WebSocket URL alone", %{ws_url: "wss://ws.example.org/k"}, {:host, "example.org"}},
    {"an http_url alone", %{http_url: "https://rpc.example.org"}, {:host, "example.org"}},
    {"subdomains of one name", %{url: "https://a.rpc.x.org", ws_url: "wss://b.x.org"},
     {:host, "x.org"}},
    {"letter case and a trailing dot", %{url: "https://RPC.X.ORG./k", ws_url: "wss://rpc.x.org"},
     {:host, "x.org"}},
    {"any port", %{url: "https://rpc.x.org:8545", ws_url: "wss://rpc.x.org:443"},
     {:host, "x.org"}},
    {"a two-label public suffix", %{url: "https://x.co.uk", ws_url: "wss://y.co.uk"},
     {:host, "co.uk"}},
    {"two URLs of one vendor",
     %{url: "https://eth-mainnet.g.alchemy.com/v2/k", ws_url: "wss://arb.alchemy.com./v2/k"},
     {:vendor, :alchemy}},
    {"a single-label host on two ports", %{url: "http://node:8545", ws_url: "ws://node:8546"},
     {:host, "node"}},
    {"IPv4 spellings",
     %{url: "http://127.0.0.1", http_url: "http://127.0.0.1.", ws_url: "ws://127.0.0.1:8546"},
     @loopback},
    {"IPv4 written as IPv6", %{url: "http://[::ffff:127.0.0.1]", ws_url: "ws://127.0.0.1"},
     @loopback},
    {"IPv6 spellings", %{url: "http://[::1]:8545", ws_url: "ws://[0:0:0:0:0:0:0:1]"},
     {:ip, {0, 0, 0, 0, 0, 0, 0, 1}}},
    {"a short IPv4 form", %{url: "http://127.1"}, nil},
    {"an IPv4 address as one number", %{url: "http://2130706433"}, nil},
    {"a hex IPv4 form", %{url: "http://0x7f.0.0.1"}, nil},
    {"an octal IPv4 form", %{url: "http://0177.0.0.1"}, nil},
    {"IPv6 with a zone", %{url: "http://[fe80::1%25eth0]:8545"}, nil},
    {"an encoded password before a name", %{url: "https://user:p%40ss@rpc.example.org/v1"},
     {:host, "example.org"}},
    {"an encoded password before a zone", %{url: "http://user:p%40ss@[fe80::1%25eth0]:8545"},
     nil},
    {"a percent in the path", %{url: "https://rpc.example.org/v1/a%2Fb"}, {:host, "example.org"}},
    {"a percent in the query", %{url: "https://rpc.example.org/v1?key=a%26b"},
     {:host, "example.org"}},
    {"a non-ASCII name", %{url: "https://bücher.example"}, nil},
    {"the ASCII form of that name", %{url: "https://xn--bcher-kva.example"},
     {:host, "xn--bcher-kva.example"}},
    {"a name alone", %{url: "http://localhost:8545"}, {:host, "localhost"}},
    {"an IP beside a name", %{url: "http://127.0.0.1", ws_url: "ws://localhost"}, nil},
    {"URLs of two hosts", %{url: "https://rpc.example.org", ws_url: "wss://ws.other.net"}, nil},
    {"a vendor and another host", %{url: "https://eth.g.alchemy.com", ws_url: "wss://alchemy.io"},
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

  test "a vendor's host with a trailing dot keeps its place after that vendor refuses" do
    other = upstream("other", "https://ethereum-rpc.publicnode.com")

    for {url, order} <- [
          {"https://eth.g.alchemy.com/v2/k", ["other", "head"]},
          {"https://eth.g.alchemy.com./v2/k", ["head", "other"]}
        ] do
      channels = [upstream("head", url), other]
      ordered = SiblingLast.order(channels, [:alchemy], & &1, fn _channel -> 0 end)
      assert Enum.map(ordered, & &1.provider_id) == order, url
    end
  end

  test "a channel without a provider config has no operator" do
    assert SiblingLast.operator(%{transport: :http}) == nil
  end

  defp upstream(id, url) do
    %{
      provider_id: id,
      instance_id: id,
      transport: :http,
      template_provider_config: %{url: url}
    }
  end
end
