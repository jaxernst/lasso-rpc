defmodule Lasso.Core.Transport.LogAddressCheckTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Transport.{LogAddressCheck, UpstreamResponse}
  alias Lasso.RPC.Response

  @wanted "0x" <> String.duplicate("aa", 20)
  @foreign "0x" <> String.duplicate("bb", 20)
  @filter LassoCore.LogAddress.filter("eth_getLogs", [%{"address" => @wanted}])

  for {label, result, verdict} <- [
        {"an empty array", "[]", :clean},
        {"logs inside the filter", ~s([{"address":"#{@wanted}","topics":["0x01"]}]), :clean},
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
         :clean},
        {"a null result", "null", :unverified},
        {"an object result", ~s({"address":"#{@foreign}"}), :unverified},
        {"a nested foreign address", ~s([{"address":"#{@wanted}","x":{"address":"#{@foreign}"}}]),
         :clean},
        {"a duplicate foreign address key",
         ~s([{"address":"#{@wanted}","address":"#{@foreign}"}]), :foreign}
      ] do
    test "#{label} is #{verdict}" do
      for padding <- [0, 600] do
        body =
          ~s({"jsonrpc":"2.0","id":"lasso-1","extra":[{"address":"#{@foreign}"}],) <>
            ~s("pad":"#{String.duplicate("0", padding)}", "result" : ) <>
            unquote(result) <> " }"

        assert {:ok, success} = UpstreamResponse.validate_unary(body, "lasso-1", 1)
        assert is_integer(success.result_offset) == (padding == 0)
        assert LogAddressCheck.verdict(success, @filter) == unquote(verdict)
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
    unreadable = success(~s({"jsonrpc":"2.0","id":1,"result":[{"data":"0x"}]}))
    foreign = success(~s({"jsonrpc":"2.0","id":1,"result":[{"address":"#{@foreign}"}]}))

    assert LogAddressCheck.check(unreadable, @filter, %{provider_id: "p"}) == unreadable
    assert_receive {:checked, %{count: 1}, %{outcome: :unverified, provider_id: "p"}}

    assert LogAddressCheck.check(foreign, @filter, %{provider_id: "p"}) ==
             {:invalid, :log_address_mismatch}

    assert_receive {:checked, %{count: 1}, %{outcome: :foreign}}

    assert LogAddressCheck.check({:error, :x}, @filter, %{}) == {:error, :x}
    assert LogAddressCheck.check(foreign, :any, %{}) == foreign
    assert LogAddressCheck.check(foreign, :unchecked, %{}) == foreign
    assert_receive {:checked, _, %{outcome: :unverified}}
    refute_received {:checked, _, _}
  end

  defp success(body), do: {:ok, %Response.Success{id: 1, jsonrpc: "2.0", raw_bytes: body}}
end
