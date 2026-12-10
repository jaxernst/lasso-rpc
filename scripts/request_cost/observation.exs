Code.require_file("measure.exs", __DIR__)

defmodule RequestCost.Observation do
  @moduledoc false

  alias Lasso.RPC.ProviderKnowledge
  alias Lasso.RPC.ProviderKnowledge.{Evidence, ReadModel, State}
  alias RequestCost.Measure

  @samples 40
  @windows 15
  @warm_subject "request-cost-warm"

  @spec run() :: map()
  def run do
    learners = ProviderKnowledge.learners()

    for {name, enabled} <-
          [{"state_only", []}, {"all", learners}] ++
            Enum.map(learners, &{&1 |> Module.split() |> List.last(), [&1]}),
        mode <- [:cold, :warm],
        into: %{} do
      task = Task.async(fn -> measure(enabled, mode) end)
      {"#{name}_#{mode}", Task.await(task, 120_000)}
    end
  end

  defp measure(learners, mode) do
    :ets.new(Measure, [:named_table, :public])
    ReadModel.create_tables!(learners)
    State.create_table!()

    now = System.system_time(:millisecond) - 10_000

    observations =
      for n <- 1..(@samples * @windows) do
        subject = if mode == :warm, do: @warm_subject, else: "request-cost-cold-#{n}"
        evidence(subject, n, now + n)
      end

    targets = observations |> Enum.map(&{&1.profile, &1.chain_id, &1.subject}) |> Enum.uniq()
    {:reply, :ok, state} = State.handle_call({:inventory, targets}, nil, %{})

    if mode == :warm do
      for n <- -127..0, do: observe(state, evidence(@warm_subject, n, now + n))
    end

    windows =
      for window <- Enum.chunk_every(observations, @samples) do
        Measure.sample(fn ->
          task =
            Task.async(fn -> Measure.root(fn -> Enum.each(window, &observe(state, &1)) end) end)

          Task.await(task)
        end)
      end

    for learner <- learners do
      %{keys: keys, invalid_state: 0, evictions: 0} = ReadModel.stats(learner)
      true = keys >= length(targets)
    end

    for metric <- [:reductions, :words], into: %{} do
      values = windows |> Enum.map(&(Map.fetch!(&1, metric) / @samples)) |> Enum.sort()

      {metric,
       %{
         median: Enum.at(values, div(@windows, 2)),
         min: hd(values),
         max: List.last(values)
       }}
    end
  end

  defp observe(state, evidence) do
    {:reply, :ok, ^state} = State.handle_call({:observe, evidence}, nil, state)
  end

  # A verified numeric log range supplies both span and depth evidence.
  defp evidence(subject, nonce, at) do
    %Evidence{
      subject: subject,
      instance_id: "request-cost",
      provider_family: "request-cost",
      profile_class: :custom,
      profile: "request-cost",
      chain_id: 1,
      transport: :http,
      partition: :client,
      method: "eth_getLogs",
      shape: {:logs_span, :number, 6},
      shape_value: 64,
      historical_resource: :logs,
      historical_age: 1_024,
      historical_height: {1_000, 1_063},
      historical_target?: true,
      outcome: :success,
      qualification: :accepted,
      result_verification: :non_empty,
      latency_us: 5_000,
      dispatch_certainty: :dispatched,
      execution_safety: :replay_safe,
      ordinal: 1,
      request_nonce: Integer.to_string(nonce),
      epoch: 0,
      origin_node: "request-cost",
      observed_at_ms: at,
      dispatched_at_ms: at
    }
  end
end

RequestCost.Observation.run()
|> Jason.encode!()
|> then(&File.write!(System.fetch_env!("LASSO_OBSERVATION_COUNT_OUTPUT"), &1))
