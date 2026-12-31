defmodule Lasso.Core.Streaming.UpstreamSubscriptionPoolConfiguredValuesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lasso.Core.Streaming.UpstreamSubscriptionPool
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Testing.{ChainHelper, MockWSProvider}

  @profile "public"

  setup do
    suffix = System.unique_integer([:positive])
    chain = 4_317_500 + rem(suffix, 100_000)
    provider = "configured_values_ws_#{suffix}"
    key = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    ws_url = "wss://rpc.example/v3/#{key}?apikey=#{key}"

    {:ok, ^provider} =
      MockWSProvider.start_mock(chain, %{
        id: provider,
        ws_url: ws_url,
        subscribe_error: JError.new(-32_000, "invalid API key for #{ws_url}"),
        priority: 1
      })

    on_exit(fn ->
      MockWSProvider.stop_mock(chain, provider)
      Lasso.ProfileChainSupervisor.stop_profile_chain(@profile, chain)
      ChainHelper.remove_chain(@profile, chain)
    end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      :ets.member(:transport_channel_cache, {@profile, chain, provider, :ws})
    end)

    %{chain: chain, provider: provider, key: key}
  end

  test "an upstream subscribe failure's log lines carry no configured value",
       ctx do
    log =
      capture_log([level: :debug, format: "$message $metadata\n", metadata: :all], fn ->
        UpstreamSubscriptionPool.subscribe_client(@profile, ctx.chain, self(), {:newHeads},
          provider_id: ctx.provider,
          request_owner_pid: self(),
          deadline_us: System.monotonic_time(:microsecond) + 500_000
        )
      end)

    assert log =~ "Upstream subscribe failed"
    assert log =~ "Failed to create upstream subscription"
    assert log =~ "#Lasso.JSONRPC.Error<code: -32000"
    refute log =~ ctx.key
  end
end
