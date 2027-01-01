defmodule Lasso.Core.Support.LogRangeLimitTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Support.LogRangeLimit
  alias Lasso.JSONRPC.Error, as: JError

  # 0x1000000 through 0x1010000: toBlock - fromBlock is 65,536.
  @params [%{"fromBlock" => "0x1000000", "toBlock" => "0x1010000"}]
  @unknown "Block range is too large: query exceeds max results or max block range of this profile's providers; reduce the eth_getLogs block range"
  @results "query exceeds max results: eth_getLogs response is too big for one request; reduce the block range"
  @hint " Try with this block range [0x1000000, 0x10003e7]"

  defp stated(cap),
    do:
      "Block range is too large: query exceeds max block range #{cap} for this profile's providers; reduce the eth_getLogs block range"

  defp refusal(message) do
    upstream = JError.new(-32_602, message, category: :invalid_params)

    assert {:ok, :upstream, %JError{code: -32_005} = error} =
             LogRangeLimit.translate("eth_getLogs", upstream, params: @params)

    error
  end

  describe "a cap stated in the refusal" do
    for {message, cap} <- [
          {"exceed maximum block range 10000", 10_000},
          {"maximum block range: 10,000 blocks", 9_999},
          {"range 65537 exceeds limit of 10000.", 9_999},
          {"block range greater than 10000 max", 10_000},
          {"eth_getLogs is limited to 10000 block range", 10_000},
          {"query spans 65537 blocks, but only 10000 are allowed for this request", 9_999},
          {"maximum allowed number of requested blocks is 10000", 9_999},
          {"block range exceeds the limit; maximum allowed is 10000 blocks", 9_999},
          {"maximum allowed number of requested blocks is 1", nil},
          {"maximum block range: 1 blocks", nil},
          {"maximum block range: 1 block", nil},
          {"maximum block range = 10000 blocks", 9_999},
          {"block range too large, max 10000 block range", nil},
          {"maximum block range: 10K", nil},
          {"maximum block range: 10 thousand", nil},
          {"maximum block range: 10'000", nil},
          {"range 65537 exceeds limit of 10,000K", nil},
          {"maximum block range: 10_000", nil},
          {"maximum block range: 10 000", nil},
          {"maximum block range: 10 K", nil},
          {"maximum block range: 10k blocks", nil},
          {"maximum block range: 1.5M", nil},
          {"block range too large: node keeps max 128 blocks of historical state", nil}
        ] do
      test "#{inspect(message)} names #{inspect(cap)}" do
        error = refusal(unquote(message))
        cap = unquote(cap)

        assert error.data.max_block_range == cap
        assert error.message == if(cap, do: stated(cap), else: @unknown)
      end
    end
  end

  # Each refusal arrives under its own code, so the classifier picks its category.
  describe "a plan that allows only a small block range" do
    @ten "Under the Free tier plan, you can make eth_getLogs requests with up to a 10 block range. Based on your parameters, this block range should work: [0x1000000, 0x1000009]. Upgrade to PAYG for expanded block range."
    @five "eth_getLogs is limited to a 5 range, upgrade your plan to increase the limit"
    @hundred "ranges over 100 blocks are not supported on free plan"
    @hundred_maximum "Maximum block range on the free plan is 100 blocks"

    # `span` is the request's toBlock - fromBlock. A request no wider than the cap gets none.
    for {code, message, span, cap, hint} <- [
          {-32_600, @five, 5, 4, ""},
          {-32_600, @five, 4, nil, ""},
          {-32_600, "eth_getLogs is limited to a 3,000 range", 65_536, 2_999, ""},
          {-32_600, "eth_getLogs is limited to an 800 range", 65_536, 799, ""},
          {-32_600, "eth_getLogs is limited to a 1 range", 65_536, nil, ""},
          {-32_600, @ten, 10, 9, " Try with this block range [0x1000000, 0x1000009]"},
          {-32_600, @ten, 9, nil, ""},
          {35, @hundred, 101, 100, ""},
          {35, @hundred, 100, nil, ""},
          {35, "ranges over 100 blocks are not supported on this tier", 101, nil, ""},
          {-32_600, String.replace(@ten, "0x1000009", "0x1000013"), 65_536, 9, ""},
          {-32_600, "you can make eth_getLogs requests with up to a 1 block range", 10, nil, ""},
          {-32_600, "you can make eth_getLogs requests with up to a 2K block range", 65_536, nil,
           ""},
          {-32_012, "getLogs request exceeded max allowed range", 65_536, nil, ""}
        ] do
      test "#{inspect(String.slice(message, 0, 80))} names #{inspect(cap)} for a span of #{span}" do
        to = "0x" <> Integer.to_string(0x1000000 + unquote(span), 16)
        cap = unquote(cap)

        assert {:ok, :upstream, %JError{code: -32_005} = error} =
                 LogRangeLimit.translate(
                   "eth_getLogs",
                   JError.new(unquote(code), unquote(message)),
                   params: [%{"fromBlock" => "0x1000000", "toBlock" => to}]
                 )

        assert error.data.max_block_range == cap
        assert error.message == if(cap, do: stated(cap), else: @unknown) <> unquote(hint)
      end
    end

    test "a refusal of one block stays the upstream's own" do
      block = [%{"fromBlock" => "0x1000000", "toBlock" => "0x1000000"}]

      for {code, message} <- [
            {-32_600, @five},
            {-32_600, @ten},
            {-32_000, @five},
            {-32_000, "Free tier max block range is 10. Upgrade your plan."},
            {-32_602, @hundred_maximum},
            {35, @hundred},
            {-32_012, "getLogs request exceeded max allowed range"}
          ] do
        error = JError.new(code, message, data: %{"plan" => "free"}, category: :invalid_params)

        assert {:capability_refusal, refusal} =
                 LogRangeLimit.translate("eth_getLogs", error, params: block)

        assert Map.take(refusal, [:code, :message, :data]) ==
                 Map.take(error, [:code, :message, :data])

        assert %{category: :capability_violation, retriable?: true, breaker_penalty?: false} =
                 refusal
      end
    end

    test "a plan maximum that does not say how it counts gives no cap" do
      error = JError.new(-32_602, @hundred_maximum)

      assert {:ok, :upstream, %{code: -32_005, data: %{max_block_range: nil}}} =
               LogRangeLimit.translate("eth_getLogs", error, params: @params)
    end

    test "an invalid argument stays terminal even when it names a range" do
      block = [%{"fromBlock" => "0x1000000", "toBlock" => "0x1000000"}]
      error = JError.new(-32_602, "invalid argument 0: maximum block range on the free plan")

      assert LogRangeLimit.translate("eth_getLogs", error, params: block) == :not_range_limit
    end

    for {code, message} <- [
          {-32_600,
           "eth_getLogs is not available on the free tier. Upgrade your plan to use it."},
          {-32_600, "eth_getLogs is limited to a 10 block range"},
          {-32_602, "invalid params: topics exceed max allowed range"}
        ] do
      test "#{inspect(message)} stays the upstream's own" do
        upstream = JError.new(unquote(code), unquote(message))

        assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) ==
                 :not_range_limit
      end
    end
  end

  describe "a range the upstream suggests" do
    for {message, expected_message} <- [
          {"query returned more than 10000 results. Try with this block range [0x1000000, 0x10003E7]",
           @results <> @hint},
          {"Log response size exceeded. this block range should work: [0x1000000, 0x10003e7]",
           @results <> @hint},
          {"query exceeds max results 20000, retry with the range 16777216-16787216",
           @results <> " Try with this block range [0x1000000, 0x1002710]"},
          {"query exceeds max results 20000, retry with the range 16777216-16842752", @results},
          {"query exceeds max results 20000, retry with the range 16777216-16842753", @results},
          {"query exceeds max results 20000, retry with the range 16777217-16787217", @results},
          {"query returned more than 10000 results. Try with this block range [0x1000001, 0x10003e7]",
           @results},
          {"response too large", @results}
        ] do
      test "#{inspect(message)}" do
        error = refusal(unquote(message))

        assert error.message == unquote(expected_message)
        assert error.data.max_block_range == nil
      end
    end
  end
end
