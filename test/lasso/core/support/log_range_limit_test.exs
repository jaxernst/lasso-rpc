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
