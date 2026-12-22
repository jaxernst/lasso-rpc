defmodule Lasso.Discovery.ChainRegistry do
  @moduledoc """
  Static registry of known EVM chain metadata.

  Pure data module — no process, no state. Maps chain IDs to human-readable names and to the
  block times Lasso ships; a chain Lasso does not ship has `block_time_ms: nil`.
  """

  @default_block_time_ms 12_000

  # The block time of each chain Lasso ships, read from the shipped profile when Lasso is built,
  # so that profile stays the one place those values are kept.
  @shipped_profile Path.expand("../../../config/profiles/public.yml", __DIR__)
  @external_resource @shipped_profile

  shipped_chains =
    @shipped_profile
    |> File.read!()
    |> String.split(~r/\r?\n---\r?\n/, parts: 2)
    |> List.last()
    |> YamlElixir.read_from_string!()
    |> Map.fetch!("chains")

  shipped_block_times =
    for {name, %{"chain_id" => id, "block_time_ms" => ms}} <- shipped_chains,
        is_integer(ms) and ms > 0,
        reduce: %{} do
      times ->
        case times do
          %{^id => ^ms} ->
            times

          %{^id => other} ->
            raise ArgumentError,
                  "config/profiles/public.yml gives chain_id #{id} two block times, #{other} and " <>
                    "#{ms} (chain #{name}); set one value"

          _ ->
            Map.put(times, id, ms)
        end
    end

  @shipped_block_times shipped_block_times

  @type chain_info :: %{
          name: String.t(),
          display_name: String.t(),
          is_testnet: boolean(),
          block_time_ms: pos_integer() | nil
        }

  @chains %{
    1 => %{
      name: "ethereum",
      display_name: "Ethereum",
      is_testnet: false
    },
    8453 => %{
      name: "base",
      display_name: "Base",
      is_testnet: false
    },
    42_161 => %{
      name: "arbitrum",
      display_name: "Arbitrum One",
      is_testnet: false
    },
    11_155_111 => %{
      name: "ethereum-sepolia",
      display_name: "Sepolia",
      is_testnet: true
    },
    84_532 => %{
      name: "base-sepolia",
      display_name: "Base Sepolia",
      is_testnet: true
    },
    421_614 => %{
      name: "arbitrum-sepolia",
      display_name: "Arbitrum Sepolia",
      is_testnet: true
    },
    10 => %{
      name: "optimism",
      display_name: "Optimism",
      is_testnet: false
    },
    137 => %{
      name: "polygon",
      display_name: "Polygon",
      is_testnet: false
    },
    130 => %{
      name: "unichain",
      display_name: "Unichain",
      is_testnet: false
    },
    480 => %{
      name: "world",
      display_name: "World Chain",
      is_testnet: false
    },
    4217 => %{
      name: "tempo",
      display_name: "Tempo",
      is_testnet: false
    },
    4663 => %{
      name: "robinhood",
      display_name: "Robinhood Chain",
      is_testnet: false
    },
    56 => %{
      name: "bsc",
      display_name: "BNB Smart Chain",
      is_testnet: false
    },
    43_114 => %{
      name: "avalanche",
      display_name: "Avalanche C-Chain",
      is_testnet: false
    },
    59_144 => %{
      name: "linea",
      display_name: "Linea",
      is_testnet: false
    },
    534_352 => %{
      name: "scroll",
      display_name: "Scroll",
      is_testnet: false
    },
    324 => %{
      name: "zksync",
      display_name: "zkSync Era",
      is_testnet: false
    },
    5000 => %{
      name: "mantle",
      display_name: "Mantle",
      is_testnet: false
    },
    81_457 => %{
      name: "blast",
      display_name: "Blast",
      is_testnet: false
    },
    143 => %{
      name: "monad",
      display_name: "Monad",
      is_testnet: false
    },
    10_143 => %{
      name: "monad-testnet",
      display_name: "Monad Testnet",
      is_testnet: true
    },
    42_431 => %{
      name: "tempo-testnet",
      display_name: "Tempo Testnet",
      is_testnet: true
    }
  }

  @spec known_ids() :: [pos_integer()]
  def known_ids, do: Map.keys(@chains)

  @spec lookup(integer()) :: {:ok, chain_info()} | :unknown
  def lookup(chain_id) when is_integer(chain_id) do
    case Map.get(@chains, chain_id) do
      nil -> :unknown
      info -> {:ok, Map.put(info, :block_time_ms, shipped_block_time_ms(chain_id))}
    end
  end

  @doc "The block time Lasso ships for a chain, or `nil` when it ships none."
  @spec shipped_block_time_ms(integer()) :: pos_integer() | nil
  def shipped_block_time_ms(chain_id), do: Map.get(@shipped_block_times, chain_id)

  @spec name_for(integer()) :: String.t()
  def name_for(chain_id) when is_integer(chain_id) do
    case lookup(chain_id) do
      {:ok, info} -> info.name
      :unknown -> "chain-#{chain_id}"
    end
  end

  @spec display_name_for(integer()) :: String.t()
  def display_name_for(chain_id) when is_integer(chain_id) do
    case lookup(chain_id) do
      {:ok, info} -> info.display_name
      :unknown -> "Chain #{chain_id}"
    end
  end

  @spec block_time_ms_for(integer()) :: pos_integer()
  def block_time_ms_for(chain_id) when is_integer(chain_id) do
    shipped_block_time_ms(chain_id) || @default_block_time_ms
  end

  @spec block_time_ms_for_name(String.t()) :: pos_integer()
  def block_time_ms_for_name(chain_name) when is_binary(chain_name) do
    case id_for_name(chain_name) do
      {:ok, chain_id} -> block_time_ms_for(chain_id)
      :unknown -> @default_block_time_ms
    end
  end

  @spec id_for_name(String.t()) :: {:ok, integer()} | :unknown
  def id_for_name(chain_name) when is_binary(chain_name) do
    case Enum.find(@chains, fn {_id, info} -> info.name == chain_name end) do
      {id, _info} -> {:ok, id}
      nil -> :unknown
    end
  end
end
