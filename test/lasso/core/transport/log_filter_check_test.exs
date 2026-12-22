defmodule Lasso.Core.Transport.LogFilterCheckTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Transport.{LogFilterCheck, UpstreamResponse}
  alias Lasso.RPC.PreparedRequest
  alias LassoCore.LogFilter

  @wanted "0x" <> String.duplicate("aa", 20)
  @foreign "0x" <> String.duplicate("bb", 20)
  @hash "0x" <> String.duplicate("99", 32)
  @other_hash "0x" <> String.duplicate("88", 32)

  @topics Map.new(1..9, &{&1, "0x" <> String.pad_leading(Integer.to_string(&1, 16), 64, "0")})

  defp t(n), do: @topics[n]

  defp row(overrides \\ %{}) do
    Map.merge(
      %{
        "address" => @wanted,
        "topics" => [@topics[1], @topics[7], @topics[2]],
        "data" => "0x",
        "blockNumber" => "0x10",
        "blockHash" => @hash,
        "logIndex" => "0x0",
        "removed" => false
      },
      overrides
    )
  end

  defp rows(list), do: Jason.encode!(list)

  @full %{
    "address" => @wanted,
    "topics" => [@topics[1], nil, [@topics[2], @topics[3]]],
    "fromBlock" => "0x10",
    "toBlock" => "0x20"
  }

  for {label, criteria, result, verdict} <- [
        {"rows inside every constraint", @full,
         quote(do: rows([row(), row(%{"blockNumber" => "0x20"})])), {:matched, false}},
        {"a genuine empty answer", @full, "[]", {:matched, false}},
        {"each topic alternative and any wildcard value", @full,
         quote(do: rows([row(), row(%{"topics" => [t(1), t(5), t(3), t(9)]})])),
         {:matched, false}},
        {"honest rows in other accepted spellings", @full,
         quote(
           do:
             rows([
               row(%{
                 "address" => String.upcase(@wanted),
                 "topics" => [
                   String.upcase(@topics[1]),
                   @topics[7],
                   "0X" <> binary_part(@topics[3], 2, 64)
                 ],
                 "blockNumber" => "0x010"
               })
             ])
         ), {:matched, false}},
        {"a wrong topic behind a good row", @full,
         quote(do: rows([row(), row(%{"topics" => [t(9), t(7), t(2)]})])), {:mismatch, :topics}},
        {"a topic outside an OR list", @full,
         quote(do: rows([row(%{"topics" => [t(1), t(7), t(4)]})])), {:mismatch, :topics}},
        {"a row short of a position that names values", @full,
         quote(do: rows([row(), row(%{"topics" => [t(1), t(7)]})])), {:mismatch, :topics}},
        {"a row below fromBlock", @full, quote(do: rows([row(), row(%{"blockNumber" => "0xf"})])),
         {:mismatch, :from_block}},
        {"a row above toBlock", @full, quote(do: rows([row(), row(%{"blockNumber" => "0x21"})])),
         {:mismatch, :to_block}},
        {"a foreign address", @full, quote(do: rows([row(), row(%{"address" => @foreign})])),
         {:mismatch, :address}},
        {"a removed row with a wrong topic", @full,
         quote(do: rows([row(%{"removed" => true, "topics" => [t(9), t(7), t(2)]})])),
         {:mismatch, :topics}},
        {"a wrong topic under a case variant of the key", @full,
         quote(
           do:
             ~s([{"address":"#{@wanted}","topics":["#{t(1)}","0x","#{t(2)}"],"blockNumber":"0x10","Topics":["#{t(9)}"]}])
         ), {:mismatch, :topics}},
        {"a right topic under only a case variant of the key", @full,
         quote(
           do:
             ~s([{"address":"#{@wanted}","TOPICS":["#{t(1)}","0x","#{t(2)}"],"blockNumber":"0x10"}])
         ), {:partial, true}},
        {"a row without a block number", @full,
         quote(do: rows([row(), Map.delete(row(), "blockNumber")])), {:partial, true}},
        {"a wrong topic beside an unreadable block number", @full,
         quote(do: rows([row(%{"blockNumber" => 16}), row(%{"topics" => [t(9), t(7), t(2)]})])),
         {:mismatch, :topics}},
        {"an address in raw bytes after its hex spelling",
         %{
           "address" => "0x" <> String.duplicate("41", 20),
           "fromBlock" => "0x10",
           "toBlock" => "0x20"
         },
         quote(
           do:
             rows([
               row(%{"address" => "0x" <> String.duplicate("41", 20)}),
               row(%{"address" => String.duplicate("A", 20)})
             ])
         ), {:partial, true}},
        {"a block hash in raw bytes after its hex spelling",
         %{"blockHash" => "0x" <> String.duplicate("41", 32)},
         quote(
           do:
             rows([
               row(%{"blockHash" => "0x" <> String.duplicate("41", 32)}),
               row(%{"blockHash" => String.duplicate("A", 32)})
             ])
         ), {:unverified, true}},
        {"a key repeated in one row beside a row lacking it", @full,
         quote(
           do:
             ~s([{"address":"#{@wanted}","topics":["#{t(1)}","0x","#{t(2)}"],"blockNumber":"0x10","blockNumber":"0x11"},{"address":"#{@wanted}","topics":["#{t(1)}","0x","#{t(2)}"]}])
         ), {:partial, true}},
        {"a null result", @full, "null", {:unverified, true}},
        {"a non-object element", @full, "[1]", {:unverified, true}},
        {"tag bounds around good rows",
         %{"address" => @wanted, "topics" => [@topics[1]], "fromBlock" => "latest"},
         quote(do: rows([row(%{"blockNumber" => "0x1"})])), {:partial, false}},
        {"a tag bound beside a numeric one",
         %{"topics" => [@topics[1]], "fromBlock" => "0x10", "toBlock" => "latest"},
         quote(do: rows([row(%{"blockNumber" => "0xfff"}), row(%{"blockNumber" => "0x1"})])),
         {:mismatch, :from_block}},
        {"a row short only of trailing wildcards",
         %{"topics" => [@topics[1], nil], "fromBlock" => "0x0", "toBlock" => "0x20"},
         quote(do: rows([row(%{"topics" => [t(1)]})])), {:partial, false}},
        {"a row with no topics against a leading wildcard",
         %{"topics" => [nil, nil], "fromBlock" => "0x0", "toBlock" => "0x20"},
         quote(do: rows([row(%{"topics" => []})])), {:partial, false}},
        {"rows from the named block", %{"blockHash" => @hash},
         quote(do: rows([row(), row(%{"blockNumber" => "0x1"})])), {:matched, false}},
        {"a row from another block", %{"blockHash" => @hash},
         quote(do: rows([row(), row(%{"blockHash" => @other_hash})])), {:mismatch, :block_hash}},
        {"an empty topic alternative list", %{"topics" => [[]]},
         quote(do: rows([row(%{"topics" => [t(9)]})])), {:unverified, false}},
        {"a null among topic alternatives", %{"topics" => [[@topics[1], nil]]},
         quote(do: rows([row(%{"topics" => [t(9)]})])), {:unverified, false}},
        {"a case variant of a filter key", %{"topics" => [@topics[1]], "Topics" => [@topics[9]]},
         quote(do: rows([row(%{"topics" => [t(9)]})])), {:unverified, false}},
        {"string and atom keys that disagree", %{"topics" => [@topics[1]], topics: [@topics[9]]},
         quote(do: rows([row(%{"topics" => [t(9)]})])), {:unverified, false}},
        {"a block hash beside a bound", %{"blockHash" => @hash, "fromBlock" => "0x10"},
         quote(do: rows([row(%{"blockHash" => @other_hash, "blockNumber" => "0x1"})])),
         {:unverified, false}},
        {"an unreadable topic filter", %{"address" => @wanted, "topics" => ["0x01"]},
         quote(do: rows([row(%{"topics" => [t(9)]}), row(%{"address" => @foreign})])),
         {:mismatch, :address}}
      ] do
    test "#{label} is #{inspect(verdict)}" do
      filter = PreparedRequest.log_filter("eth_getLogs", [unquote(Macro.escape(criteria))])
      result = unquote(result)

      for padding <- [0, 600] do
        body =
          ~s({"jsonrpc":"2.0","id":"lasso-1","extra":[{"address":"#{@foreign}"}],) <>
            ~s("pad":"#{String.duplicate("0", padding)}", "result" : ) <> result <> " }"

        assert {:ok, validated} = UpstreamResponse.parse_unary(body, LogFilter.summary(filter))
        assert {:ok, success} = UpstreamResponse.finalize_unary(validated, body, "lasso-1", 1)
        assert is_integer(success.result_offset) == (padding == 0)
        assert LogFilter.judge(filter, validated.log_rows) == unquote(verdict)

        assert {:transport, frame} = UpstreamResponse.parse_ws_frame(body)
        assert LogFilter.judge(filter, frame.log_rows) == unquote(verdict)
      end
    end
  end

  test "a reply with no checkable constraint keeps no rows" do
    filter = PreparedRequest.log_filter("eth_getLogs", [%{"fromBlock" => "latest"}])
    body = ~s({"jsonrpc":"2.0","id":1,"result":#{rows([row()])}})

    assert LogFilter.summary(filter) == nil
    assert {:ok, validated} = UpstreamResponse.parse_unary(body, LogFilter.summary(filter))
    assert validated.log_rows == :unreadable
    assert LogFilter.judge(filter, validated.log_rows) == {:unverified, false}
  end

  test "only a validated success is checked, and unverified answers are reported" do
    handler = {__MODULE__, make_ref()}
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :upstream, :log_filter_check],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:checked, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    filter = PreparedRequest.log_filter("eth_getLogs", [@full])
    tagged = PreparedRequest.log_filter("eth_getLogs", [%{"topics" => [@topics[1]]}])

    {unreadable, unreadable_rows} = validate(rows([Map.delete(row(), "blockNumber")]), filter)
    {wrong, wrong_rows} = validate(rows([row(%{"topics" => [t(9)]})]), filter)
    {good, good_rows} = validate(rows([row()]), filter)
    {:ok, unreadable_success} = unreadable

    assert LogFilterCheck.check(unreadable, unreadable_rows, filter, %{provider_id: "p"}) ==
             {:ok, %{unreadable_success | log_filter_check: :partial}}

    assert_receive {:checked, %{count: 1}, %{outcome: :unverified, provider_id: "p"}}

    assert LogFilterCheck.check(wrong, wrong_rows, filter, %{provider_id: "p"}) ==
             {:invalid, :log_filter_mismatch}

    assert_receive {:checked, %{count: 1}, %{outcome: :mismatch, constraint: :topics}}

    assert {:ok, %{log_filter_check: :matched}} =
             LogFilterCheck.check(good, good_rows, filter, %{})

    {tag_good, tag_rows} = validate(rows([row()]), tagged)

    assert {:ok, %{log_filter_check: :partial}} =
             LogFilterCheck.check(tag_good, tag_rows, tagged, %{})

    assert LogFilterCheck.check({:error, :x}, wrong_rows, filter, %{}) == {:error, :x}
    assert LogFilterCheck.check(wrong, wrong_rows, :none, %{}) == wrong

    assert {:ok, %{log_filter_check: :unverified}} =
             LogFilterCheck.check(wrong, :unreadable, {:unchecked, :malformed}, %{})

    refute_received {:checked, _, _}
  end

  test "a reply keeps one reading per distinct value, checked against a large filter" do
    wanted = for i <- 1..4_096, do: address(i)
    filter = PreparedRequest.log_filter("eth_getLogs", [%{"address" => wanted}])
    body = logs_body(List.duplicate(List.last(wanted), 2_000))
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogFilter.summary(filter))

    assert {set, 4_095, true} = validated.log_rows.address

    assert set |> Map.values() |> Enum.uniq() == [
             Base.decode16!(String.trim_leading(List.last(wanted), "0x"), case: :mixed)
           ]

    assert LogFilter.judge(filter, validated.log_rows) == {:partial, false}
  end

  test "a reply with more distinct values than the filter admits shows a wrong one" do
    wanted = for i <- 1..3, do: address(i)
    filter = PreparedRequest.log_filter("eth_getLogs", [%{"address" => wanted}])
    body = logs_body(wanted ++ [address(4), address(5)] ++ wanted)
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogFilter.summary(filter))

    assert {_set, -1, false} = validated.log_rows.address
    assert LogFilter.judge(filter, validated.log_rows) == {:mismatch, :address}
  end

  test "a frame keeps enough values for a filter of 1,024 and no more" do
    wanted = for i <- 1..1_024, do: address(i)
    filter = PreparedRequest.log_filter("eth_getLogs", [%{"address" => wanted}])
    larger = PreparedRequest.log_filter("eth_getLogs", [%{"address" => [address(0) | wanted]}])

    for {addresses, filter, verdict} <- [
          {wanted, filter, {:partial, false}},
          {wanted ++ [address(1_025)], filter, {:mismatch, :address}},
          {[address(0) | wanted], larger, {:unverified, true}},
          {[address(0) | wanted] ++ [address(1_025)], larger, {:unverified, true}},
          {[address(1_025), address(0) | wanted], larger, {:mismatch, :address}}
        ] do
      body = logs_body(addresses, "lasso-1")
      assert {:transport, validated} = UpstreamResponse.parse_ws_frame(body)
      assert LogFilter.judge(filter, validated.log_rows) == verdict
    end
  end

  test "a frame keeps enough topics for 128 alternatives at a position and no more" do
    topics = for i <- 1..129, do: t_hex(i)
    filter = PreparedRequest.log_filter("eth_getLogs", [%{"topics" => [Enum.take(topics, 128)]}])
    larger = PreparedRequest.log_filter("eth_getLogs", [%{"topics" => [[t_hex(0) | topics]]}])

    for {values, filter, verdict} <- [
          {Enum.take(topics, 128), filter, {:partial, false}},
          {topics, filter, {:mismatch, :topics}},
          {[t_hex(0) | topics], larger, {:unverified, true}},
          {[t_hex(200), t_hex(0) | topics], larger, {:mismatch, :topics}}
        ] do
      rows = Enum.map_join(values, ",", &~s({"address":"#{@wanted}","topics":["#{&1}"]}))
      body = ~s({"jsonrpc":"2.0","id":"lasso-1","result":[#{rows}]})
      assert {:transport, validated} = UpstreamResponse.parse_ws_frame(body)
      assert LogFilter.judge(filter, validated.log_rows) == verdict
    end
  end

  defp t_hex(i), do: "0x" <> String.pad_leading(Integer.to_string(i, 16), 64, "0")

  defp address(i), do: "0x" <> String.pad_leading(Integer.to_string(i, 16), 40, "0")

  defp logs_body(addresses, id \\ 1) do
    logs = Enum.map_join(addresses, ",", &~s({"address":"#{&1}","data":"0x","topics":[]}))
    ~s({"jsonrpc":"2.0","id":#{Jason.encode!(id)},"result":[#{logs}]})
  end

  defp validate(result, filter) do
    body = ~s({"jsonrpc":"2.0","id":1,"result":#{result}})
    {:ok, validated} = UpstreamResponse.parse_unary(body, LogFilter.summary(filter))
    {UpstreamResponse.finalize_unary(validated, body, 1, 1), validated.log_rows}
  end
end
