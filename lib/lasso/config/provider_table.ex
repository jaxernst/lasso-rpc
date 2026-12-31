defmodule Lasso.Config.ProviderTable do
  @moduledoc """
  The providers a provider line can name, and the chains each serves with one key.

  Each row gives the HTTP address pattern and, where the provider documents one, the
  WebSocket pattern. `{network}` is the provider's name for the chain and `{key}` the
  percent-encoded key; a chain whose address doesn't follow the pattern gives its own
  `http` and, when documented, `ws` addresses instead of a name. `docs` lists the
  provider's pages the addresses were read from on `read_on`. A chain is listed when the
  provider's own pages name its address or list the chain under a documented pattern;
  any other chain is left out.

  Chain settings and the free providers come from the shipped public profile, read when
  Lasso is compiled, so a chain's block time, monitoring and WebSocket settings are kept
  in one place. Chains with no free providers come from `config/line_chains.yml`, read
  the same way; they appear only where a provider line covers them.
  """

  @public_profile Path.expand("../../../config/profiles/public.yml", __DIR__)
  @external_resource @public_profile

  @public_chains (fn ->
                    [_meta, body] =
                      @public_profile |> File.read!() |> String.split(~r/\r?\n---\r?\n/, parts: 2)

                    {:ok, %{"chains" => chains}} = YamlElixir.read_from_string(body)
                    chains
                  end).()

  @line_chains_file Path.expand("../../../config/line_chains.yml", __DIR__)
  @external_resource @line_chains_file

  @line_chains (fn ->
                  {:ok, %{"chains" => chains}} =
                    YamlElixir.read_from_string(File.read!(@line_chains_file))

                  chains
                end).()

  defmodule Check do
    @moduledoc false

    @max_block_time_ms 12_000
    @keys ~w(chain_id name block_time_ms)

    @doc """
    The problems with a set of line chains beside the public profile's: a name in both, a
    chain id used twice, a key other than `chain_id`, `name` and `block_time_ms`, an entry
    without a name or without a positive `chain_id` or `block_time_ms`, a `block_time_ms`
    above 12 s, or a chain that no provider in `served` serves. Head checks run at twice
    the block time, so a chain that makes blocks only when it has traffic would otherwise
    be checked minutes apart.
    """
    @spec chain_errors(map(), map(), [String.t()]) :: [String.t()]
    def chain_errors(public, line, served) do
      public_ids = for {_name, %{"chain_id" => id}} <- public, into: MapSet.new(), do: id
      line = Enum.sort(line)

      Enum.flat_map(Enum.with_index(line), fn {{name, chain}, index} ->
        unknown = Enum.sort(Map.keys(chain) -- @keys)

        twin =
          positive?(chain["chain_id"]) &&
            Enum.find_value(Enum.take(line, index), fn {other, earlier} ->
              earlier["chain_id"] == chain["chain_id"] && other
            end)

        [
          Map.has_key?(public, name) && "#{name} is also a chain of the public profile",
          MapSet.member?(public_ids, chain["chain_id"]) &&
            "#{name} has the chain id of a chain of the public profile",
          twin && "#{name} has the chain id of #{twin}",
          unknown != [] && "#{name} has unknown keys: #{Enum.join(unknown, ", ")}",
          not (is_binary(chain["name"]) and String.trim(chain["name"]) != "") &&
            "#{name} needs a name",
          not positive?(chain["chain_id"]) && "#{name} needs a chain_id",
          not positive?(chain["block_time_ms"]) && "#{name} needs a block_time_ms",
          (positive?(chain["block_time_ms"]) and chain["block_time_ms"] > @max_block_time_ms) &&
            "#{name} has a block_time_ms above #{@max_block_time_ms}",
          name not in served && "#{name} is served by no provider"
        ]
        |> Enum.filter(&is_binary/1)
      end)
    end

    defp positive?(value), do: is_integer(value) and value > 0
  end

  @doc "See `Check.chain_errors/3`."
  defdelegate chain_errors(public, line, served), to: Check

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
        "https://www.alchemy.com/rpc/robinhood",
        "https://www.alchemy.com/docs/reference/subscription-api",
        "https://www.alchemy.com/rpc/avalanche",
        "https://www.alchemy.com/rpc/linea",
        "https://www.alchemy.com/rpc/monad",
        "https://www.alchemy.com/rpc/mantle",
        "https://www.alchemy.com/rpc/plasma",
        "https://www.alchemy.com/rpc/sonic",
        "https://www.alchemy.com/rpc/berachain",
        "https://www.alchemy.com/rpc/hyperliquid",
        "https://www.alchemy.com/rpc/megaeth",
        "https://www.alchemy.com/rpc/arc",
        "https://www.alchemy.com/rpc/ronin",
        "https://www.alchemy.com/rpc/pharos",
        "https://www.alchemy.com/rpc/bnb-testnet",
        "https://www.alchemy.com/rpc/avalanche-fuji"
      ],
      read_on: ~D[2026-12-26],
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
        "robinhood" => "robinhood-mainnet",
        "polygon" => "polygon-mainnet",
        "avalanche" => "avax-mainnet",
        "linea" => "linea-mainnet",
        "monad" => "monad-mainnet",
        "mantle" => "mantle-mainnet",
        "plasma" => "plasma-mainnet",
        "sonic" => "sonic-mainnet",
        "berachain" => "berachain-mainnet",
        "hyperevm" => "hyperliquid-mainnet",
        "megaeth" => "megaeth-mainnet",
        "arc" => "arc-mainnet",
        "ronin" => "ronin-mainnet",
        "pharos" => %{http: "https://pharos-mainnet.g.alchemy.com/v2/{key}"},
        "bsc-testnet" => "bnb-testnet",
        "polygon-amoy" => %{http: "https://polygon-amoy.g.alchemy.com/v2/{key}"},
        "avalanche-fuji" => "avax-fuji",
        "abstract" => "abstract-mainnet",
        "adi" => "adi-mainnet",
        "anime" => "anime-mainnet",
        "apechain" => "apechain-mainnet",
        "bob" => "bob-mainnet",
        "boba" => "boba-mainnet",
        "celo" => "celo-mainnet",
        "citrea" => "citrea-mainnet",
        "flow" => "flow-mainnet",
        "frax" => "frax-mainnet",
        "gensyn" => "gensyn-mainnet",
        "gnosis" => "gnosis-mainnet",
        "ink" => "ink-mainnet",
        "lens" => "lens-mainnet",
        "metis" => "metis-mainnet",
        "mode" => "mode-mainnet",
        "opbnb" => "opbnb-mainnet",
        "rise" => "rise-mainnet",
        "rootstock" => "rootstock-mainnet",
        "sei" => "sei-mainnet",
        "shape" => "shape-mainnet",
        "soneium" => "soneium-mainnet",
        "stable" => "stable-mainnet",
        "story" => "story-mainnet",
        "zksync" => "zksync-mainnet",
        "zora" => "zora-mainnet",
        "astar" => "astar-mainnet",
        "abstract-testnet" => "abstract-testnet",
        "adi-testnet" => "adi-testnet",
        "alpen-testnet" => "alpen-testnet",
        "arc-testnet" => "arc-testnet",
        "berachain-bepolia" => "berachain-bepolia",
        "bob-sepolia" => "bob-sepolia",
        "boba-sepolia" => "boba-sepolia",
        "celo-sepolia" => "celo-sepolia",
        "citrea-testnet" => "citrea-testnet",
        "ethereum-hoodi" => "eth-hoodi",
        "flow-testnet" => "flow-testnet",
        "gnosis-chiado" => "gnosis-chiado",
        "hyperevm-testnet" => "hyperliquid-testnet",
        "ink-sepolia" => "ink-sepolia",
        "lens-sepolia" => "lens-sepolia",
        "linea-sepolia" => "linea-sepolia",
        "mantle-sepolia" => "mantle-sepolia",
        "megaeth-testnet" => "megaeth-testnet",
        "mode-sepolia" => "mode-sepolia",
        "monad-testnet" => "monad-testnet",
        "opbnb-testnet" => "opbnb-testnet",
        "optimism-sepolia" => "opt-sepolia",
        "plasma-testnet" => "plasma-testnet",
        "rise-testnet" => "rise-testnet",
        "robinhood-testnet" => "robinhood-testnet",
        "ronin-saigon" => "ronin-saigon",
        "rootstock-testnet" => %{http: "https://rootstock-testnet.g.alchemy.com/v2/{key}"},
        "sei-testnet" => "sei-testnet",
        "shape-sepolia" => "shape-sepolia",
        "soneium-minato" => "soneium-minato",
        "sonic-testnet" => "sonic-testnet",
        "stable-testnet" => "stable-testnet",
        "story-aeneid" => "story-aeneid",
        "tempo-moderato" => "tempo-moderato",
        "unichain-sepolia" => "unichain-sepolia",
        "zksync-testnet" => "zksync-testnet",
        "zora-sepolia" => "zora-sepolia"
      }
    },
    %{
      id: "infura",
      name: "Infura",
      docs: ["https://docs.infura.io/get-started/endpoints"],
      read_on: ~D[2026-12-26],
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
        "robinhood",
        "polygon",
        "avalanche",
        "linea",
        "mantle",
        "hyperevm",
        "megaeth",
        "arc",
        "polygon-amoy",
        "avalanche-fuji"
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
        "robinhood" => "robinhood-mainnet",
        "polygon" => "polygon-mainnet",
        "avalanche" => "avalanche-mainnet",
        "linea" => "linea-mainnet",
        "monad" => "monad-mainnet",
        "mantle" => "mantle-mainnet",
        "hyperevm" => "hyperevm-mainnet",
        "megaeth" => "megaeth-mainnet",
        "arc" => "arc-mainnet",
        "bsc-testnet" => "bsc-testnet",
        "polygon-amoy" => "polygon-amoy",
        "avalanche-fuji" => "avalanche-fuji"
      }
    },
    %{
      id: "ankr",
      name: "Ankr",
      docs: ["https://www.ankr.com/docs/rpc-service/chains/chains-list/"],
      read_on: ~D[2026-12-26],
      http: "https://rpc.ankr.com/{network}/{key}",
      ws: "wss://rpc.ankr.com/{network}/ws/{key}",
      ws_chains: [
        "ethereum",
        "ethereum-sepolia",
        "base",
        "arbitrum",
        "optimism",
        "bsc",
        "world",
        "robinhood",
        "plasma"
      ],
      chains: %{
        "ethereum" => "eth",
        "ethereum-sepolia" => "eth_sepolia",
        "base" => "base",
        "arbitrum" => "arbitrum",
        "optimism" => "optimism",
        "bsc" => "bsc",
        "world" => "worldchain",
        "robinhood" => "robinhood_mainnet",
        "polygon" => "polygon",
        "avalanche" => "avalanche",
        "linea" => "linea",
        "mantle" => "mantle",
        "plasma" => "plasma",
        "sonic" => "sonic_mainnet",
        "etherlink" => "etherlink_mainnet",
        "bsc-testnet" => "bsc_testnet_chapel",
        "polygon-amoy" => "polygon_amoy",
        "avalanche-fuji" => "avalanche_fuji"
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
      read_on: ~D[2026-12-26],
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
        "robinhood" => "robinhood",
        "polygon" => "polygon",
        "avalanche" => "avalanche",
        "linea" => "linea",
        "monad" => "monad-mainnet",
        "mantle" => "mantle",
        "plasma" => %{http: "https://lb.drpc.live/plasma/{key}"},
        "sonic" => "sonic",
        "berachain" => "berachain",
        "hyperevm" => "hyperliquid",
        "etherlink" => %{http: "https://lb.drpc.live/etherlink/{key}"},
        "megaeth" => "megaeth",
        "arc" => "arc",
        "ronin" => %{http: "https://lb.drpc.live/ronin/{key}"},
        "plume" => "plume",
        "pharos" => "pharos",
        "bsc-testnet" => "bsc-testnet",
        "polygon-amoy" => "polygon-amoy",
        "avalanche-fuji" => "avalanche-fuji",
        "abstract" => "abstract",
        "adi" => "adi",
        "apechain" => "apechain",
        "bob" => %{http: "https://lb.drpc.live/bob/{key}"},
        "boba" => %{http: "https://lb.drpc.live/boba-eth/{key}"},
        "celo" => "celo",
        "frax" => "fraxtal",
        "gnosis" => "gnosis",
        "ink" => "ink",
        "lens" => "lens",
        "metis" => "metis",
        "mode" => "mode",
        "opbnb" => %{http: "https://lb.drpc.live/opbnb/{key}"},
        "rootstock" => "rootstock",
        "sei" => "sei",
        "soneium" => "soneium",
        "stable" => "stable",
        "story" => %{http: "https://lb.drpc.live/story/{key}"},
        "zksync" => "zksync",
        "zora" => "zora",
        "astar" => "astar",
        "abstract-testnet" => "abstract-sepolia",
        "alpen-testnet" => %{http: "https://lb.drpc.live/alpen-testnet/{key}"},
        "arc-testnet" => "arc-testnet",
        "berachain-bepolia" => %{http: "https://lb.drpc.live/berachain-bepolia/{key}"},
        "celo-sepolia" => "celo-sepolia",
        "ethereum-hoodi" => "hoodi",
        "gnosis-chiado" => "gnosis-chiado",
        "hyperevm-testnet" => "hyperliquid-testnet",
        "ink-sepolia" => "ink-sepolia",
        "lens-sepolia" => "lens-testnet",
        "linea-sepolia" => "linea-sepolia",
        "mantle-sepolia" => "mantle-sepolia",
        "mode-sepolia" => "mode-testnet",
        "monad-testnet" => "monad-testnet",
        "opbnb-testnet" => "opbnb-testnet",
        "optimism-sepolia" => "optimism-sepolia",
        "plasma-testnet" => %{http: "https://lb.drpc.live/plasma-testnet/{key}"},
        "robinhood-testnet" => "robinhood-testnet",
        "rootstock-testnet" => "rootstock-testnet",
        "sei-testnet" => "sei-testnet",
        "soneium-minato" => "soneium-minato",
        "tempo-moderato" => "tempo-moderato-testnet",
        "unichain-sepolia" => "unichain-sepolia",
        "zora-sepolia" => %{http: "https://lb.drpc.live/zora-sepolia/{key}"}
      }
    },
    %{
      id: "tenderly",
      name: "Tenderly",
      docs: ["https://docs.tenderly.co/node-rpc/rpc-reference"],
      read_on: ~D[2026-12-26],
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
        "tempo" => "tempo",
        "polygon" => "polygon",
        "avalanche" => "avalanche",
        "linea" => "linea",
        "monad" => "monad",
        "mantle" => "mantle",
        "plasma" => "plasma",
        "sonic" => "sonic",
        "megaeth" => "megaeth",
        "arc" => "arc",
        "ronin" => "ronin",
        "polygon-amoy" => "polygon-amoy",
        "avalanche-fuji" => "avalanche-fuji"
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
      read_on: ~D[2026-12-26],
      http: "https://{network}.blockpi.network/v1/rpc/{key}",
      ws: "wss://{network}.blockpi.network/v1/ws/{key}",
      ws_chains: [
        "ethereum",
        "ethereum-sepolia",
        "base",
        "base-sepolia",
        "optimism",
        "bsc",
        "unichain",
        "robinhood"
      ],
      chains: %{
        "ethereum" => "ethereum",
        "ethereum-sepolia" => "ethereum-sepolia",
        "base" => "base",
        "base-sepolia" => "base-sepolia",
        "optimism" => "optimism",
        "bsc" => "bsc",
        "unichain" => "unichain",
        "robinhood" => "robinhood",
        "polygon" => "polygon",
        "avalanche" => "avalanche",
        "linea" => "linea",
        "monad" => "monad",
        "mantle" => "mantle",
        "plasma" => "plasma",
        "berachain" => "berachain",
        "hyperevm" => "hyperliquid",
        "etherlink" => "etherlink",
        "arc" => "arc",
        "polygon-amoy" => "polygon-amoy"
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
        "https://www.dwellir.com/networks/world-chain",
        "https://www.dwellir.com/networks/polygon",
        "https://www.dwellir.com/networks/avalanche",
        "https://www.dwellir.com/networks/linea",
        "https://www.dwellir.com/networks/monad",
        "https://www.dwellir.com/networks/mantle",
        "https://www.dwellir.com/networks/plasma",
        "https://www.dwellir.com/networks/sonic",
        "https://www.dwellir.com/networks/berachain",
        "https://www.dwellir.com/networks/hyperliquid",
        "https://www.dwellir.com/networks/etherlink",
        "https://www.dwellir.com/networks/megaeth",
        "https://www.dwellir.com/networks/arc",
        "https://www.dwellir.com/networks/ronin"
      ],
      read_on: ~D[2026-12-26],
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
        "robinhood" => "api-robinhood-mainnet-archive",
        "polygon" => "api-polygon-mainnet-full",
        "avalanche" => %{
          http: "https://api-avalanche-mainnet-archive.n.dwellir.com/{key}/ext/bc/C/rpc"
        },
        "linea" => "api-linea-mainnet-archive",
        "monad" => "api-monad-mainnet-full",
        "mantle" => "api-mantle-mainnet",
        "plasma" => "api-plasma-mainnet",
        "sonic" => "api-sonic-mainnet-archive",
        "berachain" => "api-berachain-mainnet",
        "hyperevm" => "api-hyperliquid-mainnet-evm",
        "etherlink" => %{
          http: "https://api-etherlink-mainnet.n.dwellir.com/{key}",
          ws: "wss://api-etherlink-mainnet.n.dwellir.com/{key}/ws"
        },
        "megaeth" => "api-megaeth-mainnet",
        "arc" => "api-arc-mainnet",
        "ronin" => "api-ronin-mainnet",
        "bsc-testnet" => "api-bsc-testnet-full",
        "polygon-amoy" => "api-polygon-amoy"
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
        "https://docs.chainstack.com/docs/optimism-streaming-transactions-flashblocks",
        "https://docs.chainstack.com/docs/polygon-creating-a-polymarket-trading-openclaw-skill",
        "https://docs.chainstack.com/docs/mesc-and-chainstack",
        "https://docs.chainstack.com/reference/plasma-getting-started",
        "https://docs.chainstack.com/docs/hyperliquid-node-configuration"
      ],
      read_on: ~D[2026-12-26],
      http: "https://{network}.core.chainstack.com/{key}",
      ws: "wss://{network}.core.chainstack.com/{key}",
      ws_chains: ["ethereum", "base"],
      chains: %{
        "ethereum" => "ethereum-mainnet",
        "ethereum-sepolia" => "ethereum-sepolia",
        "base" => "base-mainnet",
        "arbitrum" => "arbitrum-mainnet",
        "optimism" => "optimism-mainnet",
        "polygon" => "polygon-mainnet",
        "plasma" => "plasma-mainnet",
        "avalanche" => %{http: "https://avalanche-mainnet.core.chainstack.com/ext/bc/C/rpc/{key}"},
        "hyperevm" => %{http: "https://hyperliquid-mainnet.core.chainstack.com/{key}/evm"}
      }
    }
  ]

  case Check.chain_errors(
         @public_chains,
         @line_chains,
         Enum.flat_map(@rows, &Map.keys(&1.chains))
       ) do
    [] ->
      :ok

    errors ->
      raise CompileError, description: "config/line_chains.yml: " <> Enum.join(errors, "; ")
  end

  @doc "Every row, in the order `lasso check-config` and errors list them."
  @spec rows() :: [map()]
  def rows, do: Application.get_env(:lasso, :provider_table, @rows)

  @doc "The row for a provider name, or nil."
  @spec fetch(String.t()) :: map() | nil
  def fetch(id), do: Enum.find(rows(), &(&1.id == id))

  @doc "The provider entry a row and key give on `chain`: id, name, url and, when documented, ws_url."
  @spec provider(map(), String.t(), String.t()) :: map()
  def provider(row, chain, key) do
    key = URI.encode(key, &URI.char_unreserved?/1)

    {http, ws} =
      case Map.fetch!(row.chains, chain) do
        %{http: http} = own ->
          {http, Map.get(own, :ws)}

        network ->
          ws = if row.ws && (row.ws_chains == :all or chain in row.ws_chains), do: row.ws
          fill = &(&1 && String.replace(&1, "{network}", network))
          {fill.(row.http), fill.(ws)}
      end

    entry = %{"id" => row.id, "name" => row.name, "url" => String.replace(http, "{key}", key)}
    if ws, do: Map.put(entry, "ws_url", String.replace(ws, "{key}", key)), else: entry
  end

  @doc "The chains of the shipped public profile."
  @spec public_chains() :: [String.t()]
  def public_chains, do: Map.keys(@public_chains)

  @doc "Every chain a provider line can set up: the public profile's, then the line-only ones."
  @spec chains() :: [String.t()]
  def chains, do: Map.keys(@public_chains) ++ Map.keys(@line_chains)

  @doc """
  A chain's settings without its providers, from the public profile or else
  `config/line_chains.yml`, or an empty map for another chain.
  """
  @spec chain_settings(String.t()) :: map()
  def chain_settings(chain) do
    case Map.fetch(@public_chains, chain) do
      {:ok, settings} -> Map.delete(settings, "providers")
      :error -> Map.get(@line_chains, chain, %{})
    end
  end

  @doc "The shipped free providers on `chain`, lowest priority first."
  @spec public_providers(String.t()) :: [map()]
  def public_providers(chain) do
    @public_chains
    |> get_in([chain, "providers"])
    |> List.wrap()
    |> Enum.sort_by(&(&1["priority"] || 0))
  end
end
