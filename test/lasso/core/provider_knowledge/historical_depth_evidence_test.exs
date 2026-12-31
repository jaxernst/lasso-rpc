defmodule Lasso.RPC.ProviderKnowledge.HistoricalDepthEvidenceTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.{AttemptIdentity, AttemptTerminal, Channel}
  alias Lasso.RPC.Learning.Subject
  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Learners.HistoricalDepth

  @now 1_700_000_000_000
  @address "0x0000000000000000000000000000000000000001"

  # The chain moves from 10,000 to 20,000, so the refused heights end up above the first
  # answered one. Only their ages, 9,500 and 9,499, separate them from it.
  @answered {:success, 9_900, 10_000}
  @refused [{:refusal, 10_500, 20_000}, {:refusal, 10_501, 20_000}]

  test "an answer above the reference head leaves the learned cutoff in place" do
    for reads <- [
          [@answered, {:success, 10_001, 10_000}] ++ @refused,
          [@answered] ++ @refused ++ [{:success, 20_001, 20_000}]
        ] do
      hint = learn(reads)

      assert %{coordinate: :age, value: 9_500} = hint
      assert HistoricalDepth.unavailable?(hint, 9_500, {10_500, 10_500})
      refute HistoricalDepth.unavailable?(hint, 100, {19_900, 19_900})
      refute HistoricalDepth.unavailable?(hint, -1, {20_001, 20_001})
    end
  end

  test "answers at and below the reference head keep their exact age and the same cutoff" do
    for {height, age} <- [{20_000, 0}, {19_999, 1}, {19_000, 1_000}] do
      read = {:success, height, 20_000}
      assert %{historical_age: ^age, historical_height: {^height, ^height}} = evidence(read, 1)
      assert %{coordinate: :age, value: 9_500} = learn([@answered | @refused] ++ [read])
    end
  end

  test "an answer deeper than the refusals still withholds the cutoff" do
    assert learn([@answered] ++ @refused ++ [{:success, 10_400, 20_000}]) == nil
  end

  test "an answer with no reference head has no age" do
    read = {:success, 20_001, nil}
    assert %{historical_age: nil, historical_height: {20_001, 20_001}} = evidence(read, 1)
    assert learn([@answered | @refused] ++ [read]) == nil
  end

  test "an answer for a tag or a hash is not depth evidence" do
    hash = %{"blockHash" => "0x" <> String.duplicate("ab", 32)}

    for block <- ["latest", "pending", hash] do
      evidence = evidence({:success, block, 20_000}, 1)
      assert %{historical_age: nil, historical_height: nil} = evidence
      assert HistoricalDepth.key(evidence) == :skip
    end
  end

  test "a refusal above the reference head has no age, so it sets no age cutoff" do
    above = [{:refusal, 20_001, 20_000}, {:refusal, 20_002, 20_000}]

    for read <- above do
      assert %{historical_age: nil, constraint_kind: :archival} = evidence(read, 1)
    end

    assert %{coordinate: :height} = learn(above)
    assert %{coordinate: :age, value: 9_500} = learn([@answered | @refused] ++ above)
  end

  test "a refusal at or below the reference head keeps its exact age" do
    assert %{historical_age: 0} = evidence({:refusal, 20_000, 20_000}, 1)
    assert %{historical_age: 9_500} = evidence({:refusal, 10_500, 20_000}, 1)
  end

  defp learn(reads) do
    reads
    |> Enum.with_index(1)
    |> Enum.reduce(nil, fn {read, n}, state ->
      evidence = evidence(read, n)
      state = state || HistoricalDepth.init(HistoricalDepth.key(evidence))
      HistoricalDepth.observe(state, evidence, @now + n)
    end)
    |> HistoricalDepth.reconcile(nil, :state, @now + 1_000)
  end

  defp evidence({kind, block, head}, n) do
    channel = %Channel{
      instance_id: "instance",
      learning_subject: %Subject{
        id: "subject",
        chain_id: 1,
        transport: :http,
        sharing_scope: :curated
      }
    }

    ctx = %{
      method: "eth_getBalance",
      params: [@address, selector(block)],
      request: %{budget: %{execution_nonce: "request-#{n}"}}
    }

    opts = [head_height: head, observed_at_ms: @now + n] ++ options(kind)
    evidence = Evidence.from_attempt(channel, ctx, fact(kind), :accepted, opts)
    {:ok, payload} = Evidence.encode(evidence)
    {:ok, decoded} = Evidence.decode(payload)
    decoded
  end

  defp selector(height) when is_integer(height), do: "0x" <> Integer.to_string(height, 16)
  defp selector(block), do: block

  # A provider only establishes a history refusal for a block its own head has reached.
  defp options(:success), do: [result_verification: :non_empty]
  defp options(:refusal), do: [constraint_kind: :archival, provider_head_height: 20_010]

  defp fact(:success), do: AttemptTerminal.Response.new(identity(), :success, 1_000)

  defp fact(:refusal),
    do:
      AttemptTerminal.Response.new(identity(), :application_error, 1_000,
        error_code: -32_000,
        error_category: :capability
      )

  defp identity do
    struct(AttemptIdentity,
      profile: "public",
      chain_id: 1,
      transport: :http,
      workload_key: "client_state",
      execution_safety: :replay_safe,
      dispatch_count: 1
    )
  end
end
