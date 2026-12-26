defmodule Lasso.Core.Support.LogRangeLimitTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Support.LogRangeLimit
  alias Lasso.JSONRPC.Error, as: JError

  # 0x1000000 through 0x1010000: toBlock - fromBlock is 65,536.
  @params [%{"fromBlock" => "0x1000000", "toBlock" => "0x1010000"}]
  @unknown "Block range is too large: query exceeds max results or max block range of this profile's providers; reduce the eth_getLogs block range"
  @results "query exceeds max results: eth_getLogs response is too big for one request; reduce the block range"
  @hint " Try with this block range [0x1000000, 0x10003e7]"
  @stated "Block range is too large: query exceeds max block range"
  @scope " for this profile's providers; reduce the eth_getLogs block range"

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
          {"maximum block range: 10,000 blocks", 10_000},
          {"range 65537 exceeds limit of 10000.", 10_000},
          {"block range greater than 10000 max", 10_000},
          {"eth_getLogs is limited to 10000 block range", 9_999},
          {"query spans 65537 blocks, but only 10000 are allowed for this request", 10_000},
          {"maximum allowed number of requested blocks is 10000", 10_000},
          {"block range exceeds the limit; maximum allowed is 10000 blocks", 10_000},
          {"maximum block range: 10K", nil},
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

  describe "a range the upstream suggests" do
    for {message, expected_message, cap} <- [
          {"query returned more than 10000 results. Try with this block range [0x1000000, 0x10003E7]",
           @results <> @hint, nil},
          {"Log response size exceeded. this block range should work: [0x1000000, 0x10003e7]",
           @results <> @hint, nil},
          {"query exceeds max results 20000, retry with the range 16777216-16787216",
           @results <> " Try with this block range [0x1000000, 0x1002710]", 10_000},
          {"query exceeds max results 20000, retry with the range 16777216-16842752", @results,
           nil},
          {"query exceeds max results 20000, retry with the range 16777216-16842753", @results,
           nil},
          {"query exceeds max results 20000, retry with the range 16777217-16787217", @results,
           nil},
          {"query returned more than 10000 results. Try with this block range [0x1000001, 0x10003e7]",
           @results, nil},
          {"response too large", @results, nil}
        ] do
      test "#{inspect(message)}" do
        error = refusal(unquote(message))

        assert error.message == unquote(expected_message)
        assert error.data.max_block_range == unquote(cap)
      end
    end
  end

  describe "refusal wordings providers send" do
    for {message, data, cap} <- [
          {"query exceeds block range limit",
           "reduce the block range; this endpoint caps the getLogs span", nil},
          {"query block range exceeds server limit, narrow your filter: 10000", nil, 10_000},
          {"invalid argument 0: block range exceeds maximum 2000", nil, 2_000},
          {"request exceeds the allowed range or size; narrow the request", nil, nil},
          {"invalid params",
           "Block range too large: maximum 9000 blocks without an access key. Try [0x99bf219, 0x99c1541], or use an access key for larger ranges.",
           9_000}
        ] do
      test "#{inspect(message)} names #{inspect(cap)}" do
        upstream =
          JError.new(-32_602, unquote(message), data: unquote(data), category: :invalid_params)

        assert {:ok, :upstream, %JError{code: -32_005} = error} =
                 LogRangeLimit.translate("eth_getLogs", upstream, params: @params)

        cap = unquote(cap)
        assert error.data.max_block_range == cap
        assert error.message == if(cap, do: stated(cap), else: @unknown)
      end
    end
  end

  describe "a -32602 that refuses no block range" do
    for message <- [
          "invalid argument 0: hex string without 0x prefix",
          "invalid argument 0: json: cannot unmarshal hex number with leading zero digits",
          "invalid params: topics exceeds limit of 4",
          "rate limit exceeded, narrow your request rate",
          "request limit reached",
          "block range extends beyond current head block: requested 74292291, head 74292282",
          "block range exceeds the current head",
          "fromBlock exceeds the allowed range"
        ] do
      test "#{inspect(message)}" do
        upstream = JError.new(-32_602, unquote(message), category: :invalid_params)

        assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) ==
                 :not_range_limit
      end
    end

    for data <- [
          ~s({"fromBlock":"0x1000000","toBlock":"0x1010000","address":"0x0000000000000000000000000000000000000001"}),
          "invalid params: expected a hex quantity for fromBlock, maximum length 66"
        ] do
      test "a string data #{inspect(data)} beneath invalid params" do
        upstream =
          JError.new(-32_602, "invalid params", data: unquote(data), category: :invalid_params)

        assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) ==
                 :not_range_limit
      end
    end

    test "an argument error in the message keeps a range in data from being read" do
      upstream =
        JError.new(-32_602, "invalid argument 0: hex string without 0x prefix",
          data: "max block range 10000",
          category: :invalid_params
        )

      assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) == :not_range_limit
    end

    test "a result cap stays a result refusal and names no block range" do
      error = refusal("too many results, narrow your filter")

      assert error.message == @results
      assert error.data.max_block_range == nil
    end
  end

  # Each refusal arrives with its own code, so the classifier, not the test, picks its category.
  describe "a plan that allows only a small block range" do
    @alchemy "Under the Free tier plan, you can make eth_getLogs requests with up to a 10 block range. Based on your parameters, this block range should work: [0x1000000, 0x1000009]. Upgrade to PAYG for expanded block range."

    for {{code, message, expected_message, cap}, index} <-
          Enum.with_index([
            {-32_600, @alchemy,
             "#{@stated} 9#{@scope} Try with this block range [0x1000000, 0x1000009]", 9},
            {-32_600, String.replace(@alchemy, "0x1000009", "0x1000004"),
             "#{@stated} 4#{@scope} Try with this block range [0x1000000, 0x1000004]", 4},
            {-32_600, String.replace(@alchemy, "0x1000009", "0x1000013"), "#{@stated} 9#{@scope}",
             9},
            {-32_600,
             "Under the Free tier plan, you can make eth_getLogs requests with up to a 1 block range. Upgrade to PAYG for expanded block range.",
             @unknown, nil},
            {35, "ranges over 100 blocks are not supported on free plan",
             "#{@stated} 100#{@scope}", 100},
            {-32_600,
             "eth_getLogs is limited to a 5 range, upgrade from discover plan at quicknode.com to increase the limit",
             "#{@stated} 4#{@scope}", 4},
            {-32_200, "query exceeds max results 10000, retry with the range 16777216-16787216",
             @results <> " Try with this block range [0x1000000, 0x1002710]", 10_000},
            {-32_200, "query exceeds max results 10000", @results, nil},
            {-32_012, "getLogs request exceeded max allowed range", @unknown, nil},
            {-32_000, "query returned more than 10,000 results", @results, nil},
            {-32_600,
             "Under the Free tier plan, you can make eth_getLogs requests with up to a 2K block range. Upgrade to PAYG for expanded block range.",
             @unknown, nil},
            {-32_000,
             "block range too large: plans from $49 per month at 2,000 requests a second",
             @unknown, nil},
            {-32_000, "ranges over the free plan limit are not supported until 2027-01-15",
             @unknown, nil}
          ]) do
      test "#{index}: #{code} #{inspect(String.slice(message, 0, 90))} names #{inspect(cap)}" do
        upstream = JError.new(unquote(code), unquote(message))

        assert {:ok, :upstream, %JError{code: -32_005} = error} =
                 LogRangeLimit.translate("eth_getLogs", upstream, params: @params)

        assert error.data.max_block_range == unquote(cap)
        assert error.message == unquote(expected_message)
      end
    end

    test "a method the plan excludes stays the upstream's plan restriction" do
      upstream =
        JError.new(
          -32_600,
          "eth_getLogs is not available on the free tier. Upgrade your plan to use it."
        )

      assert upstream.category == :capability_violation
      assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) == :not_range_limit
      refute LogRangeLimit.plan_range_refusal?(upstream)
    end

    test "an argument error that mentions a max allowed range stays an argument error" do
      upstream = JError.new(-32_602, "invalid params: topics exceed max allowed range")

      assert LogRangeLimit.translate("eth_getLogs", upstream, params: @params) == :not_range_limit
    end
  end

  describe "a one-block read refused for range or size" do
    test "asks the client to narrow the filter, not to suspect missing history" do
      params = [%{"fromBlock" => "0x1000000", "toBlock" => "0x1000000"}]

      upstream =
        JError.new(-32_602, "request exceeds the allowed range or size; narrow the request",
          category: :invalid_params
        )

      assert {:ok, :upstream, %JError{code: -32_005} = error} =
               LogRangeLimit.translate("eth_getLogs", upstream, params: params)

      assert error.data.action == :narrow_filter
    end

    for {params, action} <- [
          {[%{"fromBlock" => "latest"}], :narrow_filter},
          {[%{"toBlock" => "latest"}], :narrow_filter},
          {[%{}], :narrow_filter},
          {[%{"fromBlock" => nil, "toBlock" => nil}], :narrow_filter},
          {[%{"fromBlock" => "0x1000000"}], :reduce_block_range},
          {[%{"toBlock" => "0x1010000"}], :reduce_block_range}
        ] do
      test "reads a missing endpoint as latest in #{inspect(params)}" do
        upstream =
          JError.new(-32_602, "request exceeds the allowed range or size; narrow the request")

        assert {:ok, :upstream, error} =
                 LogRangeLimit.translate("eth_getLogs", upstream,
                   params: unquote(Macro.escape(params))
                 )

        assert error.data.action == unquote(action)
      end
    end
  end
end
