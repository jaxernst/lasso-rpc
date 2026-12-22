defmodule Lasso.Core.Transport.LogAddressCheckTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Transport.{LogAddressCheck, UpstreamResponse}

  @wanted "0x" <> String.duplicate("aa", 20)
  @foreign "0x" <> String.duplicate("bb", 20)
  @filter LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => @wanted}])

  for {label, result, verdict} <- [
        {"an empty array", "[]", :matched},
        {"logs inside the filter", ~s([{"address":"#{@wanted}","topics":["0x01"]}]), :matched},
        {"a foreign log behind a valid one",
         ~s([{"address":"#{@wanted}","logIndex":"0x0"},{"address":"#{@foreign}","logIndex":"0x0"}]),
         :foreign},
        {"a foreign log ahead of an unreadable one",
         ~s([{"address":"#{@foreign}"},{"data":"0x"}]), :foreign},
        {"a log with no address", ~s([{"data":"0x"}]), :unverified},
        {"a log with a non-string address", ~s([{"address":{"address":"#{@wanted}"}}]),
         :unverified},
        {"a non-object element", ~s([1]), :unverified},
        {"an empty log object", ~s([{}]), :unverified},
        {"an escaped address key", ~s([{"addr\\u0065ss":"#{@foreign}"}]), :foreign},
        {"spaced members", ~s([ { "address" : "#{@wanted}" } , { "address":"#{@wanted}"} ]),
         :matched},
        {"a null result", "null", :unverified},
        {"an object result", ~s({"address":"#{@foreign}"}), :unverified},
        {"a nested foreign address", ~s([{"address":"#{@wanted}","x":{"address":"#{@foreign}"}}]),
         :matched},
        {"a duplicate foreign address key",
         ~s([{"address":"#{@wanted}","address":"#{@foreign}"}]), :foreign},
        {"a case-insensitive reader's foreign address",
         ~s([{"address":"#{@wanted}","Address":"#{@foreign}"}]), :foreign},
        {"a foreign address in a Unicode case variant",
         ~s([{"addre\\u017f\\u017f":"#{@foreign}","address":"#{@wanted}"}]), :foreign},
        {"a matching alias without the standard key", ~s([{"ADDRESS":"#{@wanted}"}]),
         :unverified},
        {"an unrelated key with a common prefix",
         ~s([{"address":"#{@wanted}","address2":"#{@foreign}"}]), :matched},
        {"a case variant past the filter's size",
         ~s([{"address":"#{@wanted}"},{"address":"#{String.upcase(@wanted)}"}]), :matched},
        {"a foreign log two past the filter's size",
         ~s([{"address":"#{@wanted}"},{"address":"#{String.upcase(@wanted)}"},{"address":"#{@foreign}"}]),
         :foreign},
        {"a foreign log after malformed addresses",
         ~s([{"address":"0x01"},{"address":"0x02"},{"address":"#{@foreign}"}]), :foreign}
      ] do
    test "#{label} is #{verdict}" do
      for padding <- [0, 600] do
        body =
          ~s({"jsonrpc":"2.0","id":"lasso-1","extra":[{"address":"#{@foreign}"}],) <>
            ~s("pad":"#{String.duplicate("0", padding)}", "result" : ) <>
            unquote(result) <> " }"

        assert {:ok, validated} =
                 UpstreamResponse.parse_unary(body, LogAddressCheck.limit(@filter))

        assert {:ok, success} = UpstreamResponse.finalize_unary(validated, body, "lasso-1", 1)
        assert is_integer(success.result_offset) == (padding == 0)
        assert LassoCore.LogAddress.verdict(@filter, validated.log_addresses) == unquote(verdict)
      end
    end
  end

  test "only a validated success is checked, and unverified answers are reported" do
    handler = {__MODULE__, make_ref()}
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :upstream, :log_address_check],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:checked, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {unreadable, unreadable_logs} =
      validate(~s({"jsonrpc":"2.0","id":1,"result":[{"data":"0x"}]}))

    {foreign, foreign_logs} =
      validate(~s({"jsonrpc":"2.0","id":1,"result":[{"address":"#{@foreign}"}]}))

    {matching, matching_logs} =
      validate(~s({"jsonrpc":"2.0","id":1,"result":[{"address":"#{@wanted}"}]}))

    {:ok, unreadable_success} = unreadable
    {:ok, foreign_success} = foreign

    assert LogAddressCheck.check(unreadable, unreadable_logs, @filter, %{provider_id: "p"}) ==
             {:ok, %{unreadable_success | log_address_check: :unverified}}

    assert_receive {:checked, %{count: 1}, %{outcome: :unverified, provider_id: "p"}}

    assert LogAddressCheck.check(foreign, foreign_logs, @filter, %{provider_id: "p"}) ==
             {:invalid, :log_address_mismatch}

    assert_receive {:checked, %{count: 1}, %{outcome: :foreign}}

    assert {:ok, %{log_address_check: :matched}} =
             LogAddressCheck.check(matching, matching_logs, @filter, %{})

    assert LogAddressCheck.check({:error, :x}, foreign_logs, @filter, %{}) == {:error, :x}
    assert LogAddressCheck.check(foreign, foreign_logs, :none, %{}) == foreign

    assert LogAddressCheck.check(foreign, foreign_logs, :any, %{}) ==
             {:ok, %{foreign_success | log_address_check: :unrestricted}}

    assert LogAddressCheck.check(foreign, foreign_logs, :unchecked, %{}) ==
             {:ok, %{foreign_success | log_address_check: :unverified}}

    assert_receive {:checked, _, %{outcome: :unverified}}
    refute_received {:checked, _, _}
  end

  test "a reply keeps one reading per distinct address, checked against a large filter" do
    wanted = for i <- 1..4_096, do: address(i)
    many = LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => wanted}])
    body = logs_body(List.duplicate(List.last(wanted), 2_000))
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogAddressCheck.limit(many))

    assert map_size(elem(validated.log_addresses, 0)) == 1
    assert LassoCore.LogAddress.verdict(many, validated.log_addresses) == :matched
  end

  test "a reply with more distinct addresses than the filter admits shows a foreign one" do
    wanted = for i <- 1..3, do: address(i)
    filter = LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => wanted}])
    body = logs_body(wanted ++ [address(4), address(5)] ++ wanted)
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogAddressCheck.limit(filter))

    assert map_size(elem(validated.log_addresses, 0)) == 4
    assert LassoCore.LogAddress.verdict(filter, validated.log_addresses) == :foreign
  end

  test "a frame keeps enough addresses for a filter of 1,024 and no more" do
    wanted = for i <- 1..1_024, do: address(i)
    filter = LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => wanted}])
    larger = LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => [address(0) | wanted]}])

    for {addresses, filter, verdict} <- [
          {wanted, filter, :matched},
          {wanted ++ [address(1_025)], filter, :foreign},
          {[address(0) | wanted], larger, :unverified},
          {[address(0) | wanted] ++ [address(1_025)], larger, :unverified},
          {[address(1_025), address(0) | wanted], larger, :foreign}
        ] do
      body = logs_body(addresses, "lasso-1")
      assert {:transport, validated} = UpstreamResponse.parse_ws_frame(body)
      assert LassoCore.LogAddress.verdict(filter, validated.log_addresses) == verdict
    end
  end

  defp address(i), do: "0x" <> String.pad_leading(Integer.to_string(i, 16), 40, "0")

  defp logs_body(addresses, id \\ 1) do
    logs = Enum.map_join(addresses, ",", &~s({"address":"#{&1}","data":"0x","topics":[]}))
    ~s({"jsonrpc":"2.0","id":#{Jason.encode!(id)},"result":[#{logs}]})
  end

  defp validate(body) do
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogAddressCheck.limit(@filter))
    {UpstreamResponse.finalize_unary(validated, body, 1, 1), validated.log_addresses}
  end
end
