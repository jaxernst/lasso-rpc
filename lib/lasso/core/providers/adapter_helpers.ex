defmodule Lasso.RPC.Providers.AdapterHelpers do
  @moduledoc """
  Shared utilities for provider adapters.

  This module provides common functionality used across multiple adapter implementations,
  reducing code duplication and ensuring consistent behavior.
  """

  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.HeadEvidence
  alias Lasso.RPC.ChainState

  @spec get_adapter_config(map(), atom(), any()) :: any()
  def get_adapter_config(ctx, key, default) when is_map(ctx) and is_atom(key) do
    adapter_config =
      ctx
      |> Map.get(:provider_config, %{})
      |> Map.get(:adapter_config)

    case adapter_config do
      nil -> default
      %{} = config -> Map.get(config, key, default)
      _ -> default
    end
  end

  @spec validate_block_range(list(), map(), pos_integer()) :: :ok | {:error, term()}
  def validate_block_range([%{"fromBlock" => from, "toBlock" => to}], ctx, limit) do
    with {:ok, range} <- compute_block_range(from, to, ctx),
         true <- range > limit do
      {:error, {:max_block_range, limit}}
    else
      _ -> :ok
    end
  end

  def validate_block_range(_params, _ctx, _limit), do: :ok

  @spec compute_block_range(term(), term(), map()) :: {:ok, non_neg_integer()} | :error
  def compute_block_range(from_block, to_block, ctx) do
    with {:ok, from_num} <- parse_block_number(from_block, ctx),
         {:ok, to_num} <- parse_block_number(to_block, ctx) do
      {:ok, abs(to_num - from_num)}
    else
      _ -> :error
    end
  end

  @spec parse_block_number(term(), map()) :: {:ok, non_neg_integer()} | :error
  def parse_block_number("latest", ctx), do: resolve_current_block(ctx)
  def parse_block_number("earliest", _ctx), do: {:ok, 0}
  def parse_block_number("pending", ctx), do: resolve_current_block(ctx)

  def parse_block_number("0x" <> hex, _ctx) do
    case Integer.parse(hex, 16) do
      {num, ""} -> {:ok, num}
      _ -> :error
    end
  end

  def parse_block_number(num, _ctx) when is_integer(num), do: {:ok, num}
  def parse_block_number(_value, _ctx), do: :error

  @spec estimate_current_block(map()) :: non_neg_integer()
  def estimate_current_block(ctx) do
    case Map.get(ctx, :chain_id) do
      chain_id when is_integer(chain_id) and chain_id > 0 ->
        estimate_current_block_for_profile(ctx, chain_id)

      _ ->
        0
    end
  end

  defp estimate_current_block_for_profile(%{profile: profile}, chain_id)
       when is_binary(profile) do
    case HeadEvidence.snapshot(profile, chain_id) do
      {:ok, %HeadSnapshot{qualification: :qualified, reference_height: height}}
      when is_integer(height) ->
        height

      _unavailable ->
        0
    end
  end

  defp estimate_current_block_for_profile(_ctx, chain_id) do
    case ChainState.consensus_height(chain_id) do
      {:ok, height} -> height
      {:error, _} -> 0
    end
  end

  defp resolve_current_block(ctx) do
    case estimate_current_block(ctx) do
      0 -> :error
      height -> {:ok, height}
    end
  end
end
