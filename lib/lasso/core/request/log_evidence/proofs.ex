defmodule Lasso.RPC.LogEvidence.Proofs do
  @moduledoc """
  When each upstream instance last served, under `verify_logs: after`, a logs answer its block's
  receipts contradict: one row per profile, chain and instance, so the table is as bounded as the
  configuration. Selection reads it to put such an upstream last for `eth_getLogs` while the
  chain's `verify_logs_defer_s` lasts.
  """

  @table :lasso_log_proofs

  @type key :: {profile :: String.t(), chain_id :: pos_integer(), instance_id :: String.t()}

  @spec create_table!() :: atom()
  def create_table!, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @spec record(key()) :: true
  def record(key), do: :ets.insert(@table, {key, System.monotonic_time(:second)})

  @doc "Whether the instance's last proof is younger than the plan's `verify_logs_defer_s`."
  @spec defers?(map(), String.t()) :: boolean()
  def defers?(%{verify_logs: "after", verify_logs_defer_s: defer_s} = plan, instance_id)
      when defer_s > 0 do
    case :ets.lookup(@table, {plan.profile, plan.chain_id, instance_id}) do
      [{_key, at_s}] -> System.monotonic_time(:second) - at_s < defer_s
      [] -> false
    end
  end

  def defers?(_plan, _instance_id), do: false
end
