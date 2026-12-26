defmodule Lasso.Config.ProviderTable do
  @moduledoc """
  The providers a provider line can name, and the chains each serves with one key.

  Each row gives the HTTP address pattern and, where the provider documents one, the
  WebSocket pattern. `{network}` is the provider's name for the chain and `{key}` the
  percent-encoded key. `docs` lists the provider's pages the patterns were read from on
  `read_on`. A chain is listed when the provider's own pages name its address or list the
  chain under a documented pattern; any other chain is left out.

  Chain settings and the free providers come from the shipped public profile, read when
  Lasso is compiled, so a chain's block time, monitoring and WebSocket settings are kept
  in one place.
  """

  @public_profile Path.expand("../../../config/profiles/public.yml", __DIR__)
  @external_resource @public_profile

  @public_chains (fn ->
                    [_meta, body] =
                      @public_profile |> File.read!() |> String.split(~r/\r?\n---\r?\n/, parts: 2)

                    {:ok, %{"chains" => chains}} = YamlElixir.read_from_string(body)
                    chains
                  end).()

  @rows [
    %{
      id: "alchemy",
      name: "Alchemy",
      docs: [
        "https://www.alchemy.com/docs/reference/node-supported-chains",
        "https://www.alchemy.com/rpc/ethereum",
        "https://www.alchemy.com/rpc/ethereum-sepolia",
        "https://www.alchemy.com/rpc/base",
        "https://www.alchemy.com/rpc/base-sepolia",
        "https://www.alchemy.com/rpc/arbitrum",
        "https://www.alchemy.com/rpc/arbitrum-sepolia",
        "https://www.alchemy.com/rpc/optimism",
        "https://www.alchemy.com/rpc/bnb",
        "https://www.alchemy.com/rpc/unichain",
        "https://www.alchemy.com/rpc/worldchain",
        "https://www.alchemy.com/rpc/tempo",
        "https://www.alchemy.com/rpc/robinhood"
      ],
      read_on: ~D[2026-12-25],
      http: "https://{network}.g.alchemy.com/v2/{key}",
      # Each chain's /rpc page prints its WebSocket address with the key.
      ws: "wss://{network}.g.alchemy.com/v2/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "eth-mainnet",
        "ethereum-sepolia" => "eth-sepolia",
        "base" => "base-mainnet",
        "base-sepolia" => "base-sepolia",
        "arbitrum" => "arb-mainnet",
        "arbitrum-sepolia" => "arb-sepolia",
        "optimism" => "opt-mainnet",
        "bsc" => "bnb-mainnet",
        "unichain" => "unichain-mainnet",
        "world" => "worldchain-mainnet",
        "tempo" => "tempo-mainnet",
        "robinhood" => "robinhood-mainnet"
      }
    },
    %{
      id: "infura",
      name: "Infura",
      docs: ["https://docs.metamask.io/services/get-started/endpoints/"],
      read_on: ~D[2026-12-24],
      http: "https://{network}.infura.io/v3/{key}",
      ws: "wss://{network}.infura.io/ws/v3/{key}",
      ws_chains: [
        "ethereum",
        "ethereum-sepolia",
        "base",
        "base-sepolia",
        "arbitrum",
        "arbitrum-sepolia",
        "optimism",
        "bsc",
        "robinhood"
      ],
      chains: %{
        "ethereum" => "mainnet",
        "ethereum-sepolia" => "sepolia",
        "base" => "base-mainnet",
        "base-sepolia" => "base-sepolia",
        "arbitrum" => "arbitrum-mainnet",
        "arbitrum-sepolia" => "arbitrum-sepolia",
        "optimism" => "optimism-mainnet",
        "bsc" => "bsc-mainnet",
        "unichain" => "unichain-mainnet",
        "robinhood" => "robinhood-mainnet"
      }
    },
    %{
      id: "ankr",
      name: "Ankr",
      docs: ["https://www.ankr.com/docs/rpc-service/chains/chains-list/"],
      read_on: ~D[2026-12-25],
      http: "https://rpc.ankr.com/{network}/{key}",
      ws: "wss://rpc.ankr.com/{network}/ws/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "eth",
        "ethereum-sepolia" => "eth_sepolia",
        "base" => "base",
        "arbitrum" => "arbitrum",
        "optimism" => "optimism",
        "bsc" => "bsc",
        "world" => "worldchain",
        "robinhood" => "robinhood_mainnet"
      }
    },
    %{
      id: "drpc",
      name: "dRPC",
      docs: [
        "https://drpc.org/docs/gettingstarted/firstrequest",
        "https://drpc.org/docs/subscriptions/evm",
        "https://drpc.org/chainlist"
      ],
      read_on: ~D[2026-12-25],
      http: "https://lb.drpc.live/{network}/{key}",
      ws: "wss://lb.drpc.org/{network}/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "ethereum",
        "ethereum-sepolia" => "sepolia",
        "base" => "base",
        "base-sepolia" => "base-sepolia",
        "arbitrum" => "arbitrum",
        "arbitrum-sepolia" => "arbitrum-sepolia",
        "optimism" => "optimism",
        "bsc" => "bsc",
        "unichain" => "unichain",
        "world" => "worldchain",
        "tempo" => "tempo-mainnet",
        "robinhood" => "robinhood"
      }
    },
    %{
      id: "tenderly",
      name: "Tenderly",
      docs: ["https://docs.tenderly.co/node-rpc/rpc-reference"],
      read_on: ~D[2026-12-24],
      http: "https://{network}.gateway.tenderly.co/{key}",
      ws: "wss://{network}.gateway.tenderly.co/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "mainnet",
        "ethereum-sepolia" => "sepolia",
        "base" => "base",
        "base-sepolia" => "base-sepolia",
        "arbitrum" => "arbitrum",
        "arbitrum-sepolia" => "arbitrum-sepolia",
        "optimism" => "optimism",
        "unichain" => "unichain",
        "tempo" => "tempo"
      }
    },
    %{
      id: "blockpi",
      name: "BlockPI",
      docs: [
        "https://docs.blockpi.io/basic-tutorials/wallet-set-up/manually-add-network-in-metamask",
        "https://docs.blockpi.io/basic-tutorials/best-practices",
        "https://docs.blockpi.io/build/supported-networks-and-advanced-features"
      ],
      read_on: ~D[2026-12-25],
      http: "https://{network}.blockpi.network/v1/rpc/{key}",
      ws: "wss://{network}.blockpi.network/v1/ws/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "ethereum",
        "ethereum-sepolia" => "ethereum-sepolia",
        "base" => "base",
        "base-sepolia" => "base-sepolia",
        "optimism" => "optimism",
        "bsc" => "bsc",
        "unichain" => "unichain",
        "robinhood" => "robinhood"
      }
    },
    %{
      id: "dwellir",
      name: "Dwellir",
      docs: [
        "https://www.dwellir.com/docs/ethereum",
        "https://www.dwellir.com/docs/base",
        "https://www.dwellir.com/docs/arbitrum",
        "https://www.dwellir.com/docs/optimism",
        "https://www.dwellir.com/docs/bsc",
        "https://www.dwellir.com/docs/tempo",
        "https://www.dwellir.com/docs/robinhood",
        "https://www.dwellir.com/docs/world-chain",
        "https://www.dwellir.com/docs/llms.txt",
        "https://www.dwellir.com/networks/arbitrum",
        "https://www.dwellir.com/networks/binance-smart-chain",
        "https://www.dwellir.com/networks/tempo",
        "https://www.dwellir.com/networks/world-chain"
      ],
      read_on: ~D[2026-12-25],
      http: "https://{network}.n.dwellir.com/{key}",
      ws: "wss://{network}.n.dwellir.com/{key}",
      ws_chains: :all,
      chains: %{
        "ethereum" => "api-ethereum-mainnet",
        "ethereum-sepolia" => "api-ethereum-sepolia",
        "base" => "api-base-mainnet-archive",
        "base-sepolia" => "api-base-sepolia-archive",
        "arbitrum" => "api-arbitrum-mainnet-archive",
        "optimism" => "api-optimism-mainnet-archive",
        "bsc" => "api-bsc-mainnet-full",
        "world" => "api-worldchain-mainnet",
        "tempo" => "api-tempo-mainnet",
        "robinhood" => "api-robinhood-mainnet-archive"
      }
    },
    %{
      id: "thirdweb",
      name: "thirdweb",
      docs: ["https://portal.thirdweb.com/typescript/v5/client"],
      read_on: ~D[2026-12-24],
      http: "https://{network}.rpc.thirdweb.com/{key}",
      ws: nil,
      ws_chains: [],
      chains: %{
        "ethereum" => "1",
        "ethereum-sepolia" => "11155111",
        "base" => "8453",
        "base-sepolia" => "84532",
        "arbitrum" => "42161",
        "arbitrum-sepolia" => "421614",
        "optimism" => "10",
        "bsc" => "56",
        "unichain" => "130"
      }
    },
    %{
      id: "chainstack",
      name: "Chainstack",
      docs: [
        "https://docs.chainstack.com/docs/multichain-api",
        "https://docs.chainstack.com/docs/evm-node-connection-http-vs-websocket",
        "https://docs.chainstack.com/docs/ethereum-dencun-rundown-with-examples",
        "https://docs.chainstack.com/docs/base-streaming-transactions",
        "https://docs.chainstack.com/reference/arbitrum-tracetransaction",
        "https://docs.chainstack.com/docs/optimism-streaming-transactions-flashblocks"
      ],
      read_on: ~D[2026-12-25],
      http: "https://{network}.core.chainstack.com/{key}",
      ws: "wss://{network}.core.chainstack.com/{key}",
      ws_chains: ["ethereum", "base"],
      chains: %{
        "ethereum" => "ethereum-mainnet",
        "ethereum-sepolia" => "ethereum-sepolia",
        "base" => "base-mainnet",
        "arbitrum" => "arbitrum-mainnet",
        "optimism" => "optimism-mainnet"
      }
    }
  ]

  @doc "Every row, in the order `lasso check-config` and errors list them."
  @spec rows() :: [map()]
  def rows, do: Application.get_env(:lasso, :provider_table, @rows)

  @doc "The row for a provider name, or nil."
  @spec fetch(String.t()) :: map() | nil
  def fetch(id), do: Enum.find(rows(), &(&1.id == id))

  @doc "The provider entry a row and key give on `chain`: id, name, url and, when documented, ws_url."
  @spec provider(map(), String.t(), String.t()) :: map()
  def provider(row, chain, key) do
    network = Map.fetch!(row.chains, chain)
    key = URI.encode(key, &URI.char_unreserved?/1)
    fill = &(&1 |> String.replace("{network}", network) |> String.replace("{key}", key))
    entry = %{"id" => row.id, "name" => row.name, "url" => fill.(row.http)}

    if row.ws && (row.ws_chains == :all or chain in row.ws_chains),
      do: Map.put(entry, "ws_url", fill.(row.ws)),
      else: entry
  end

  @doc "The chains of the shipped public profile."
  @spec public_chains() :: [String.t()]
  def public_chains, do: Map.keys(@public_chains)

  @doc "A shipped chain's settings without its providers, or an empty map for another chain."
  @spec chain_settings(String.t()) :: map()
  def chain_settings(chain), do: @public_chains |> Map.get(chain, %{}) |> Map.delete("providers")

  @doc "The shipped free providers on `chain`, lowest priority first."
  @spec public_providers(String.t()) :: [map()]
  def public_providers(chain) do
    @public_chains
    |> get_in([chain, "providers"])
    |> List.wrap()
    |> Enum.sort_by(&(&1["priority"] || 0))
  end
end
