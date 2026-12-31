defmodule Lasso.Harness.LogsTopicFilterTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-websocket-8"]

  @first "0x" <> String.duplicate("a1", 32)
  @second "0x" <> String.duplicate("b2", 32)
  @unprefixed String.duplicate("a1", 32)
  @unlisted "0x" <> String.duplicate("c3", 32)

  # What a client sends in the first topic position, and what the upstream must receive there.
  @malformed [
    {["0xzz", nil], ["0xzz", nil]},
    {[nil, "0xzz"], ["0xzz", nil]},
    {[nil, @first, "0xabcd"], [@first, "0xabcd", nil]},
    {[@unprefixed, nil], [@unprefixed, nil]},
    {[nil, @unprefixed], [@unprefixed, nil]},
    {[false, nil], [false, nil]},
    {[nil, false], [false, nil]},
    {[nil, 1], [1, nil]},
    {[[nil]], [[nil]]}
  ]

  test "a malformed topic beside a null is still refused, and a valid one still matches any topic" do
    fleet = Fleet.start!(self(), "logs-topics")

    try do
      Fleet.script(fleet, "eth_subscribe", [], {:respond, &subscribe_answer/1})

      tenant =
        Tenant.open!([fleet],
          providers: %{fleet.name => %{"ws_url" => fleet.ws_url, "subscribe_new_heads" => true}}
        )

      try do
        Rpc.await_upstream_websocket(tenant, fleet)
        listed = wire!(tenant, fleet)
        bare = wire!(tenant, fleet)

        try do
          for {{sent, _received}, id} <- Enum.with_index(@malformed, 1) do
            reply = subscribe(listed, [sent, @second], id)
            assert %{"id" => ^id, "error" => %{"code" => _}} = reply
            refute Map.has_key?(reply, "result")
          end

          assert Enum.map(logs_subscriptions(fleet), &topics/1) ==
                   for({_sent, received} <- @malformed, do: [received, @second])

          assert %{"result" => listed_id} = subscribe(listed, [[nil, @first], @second], 10)
          assert %{"result" => bare_id} = subscribe(bare, [nil, @second], 11)

          assert [shared] = Enum.drop(logs_subscriptions(fleet), length(@malformed))
          assert topics(shared) == [nil, @second]

          log = log([@unlisted, @second])
          Fleet.notify(shared, log)

          for {wire, id} <- [{listed, listed_id}, {bare, bare_id}] do
            assert %{"params" => %{"subscription" => ^id, "result" => ^log}} = frame(wire)
          end
        after
          for wire <- [listed, bare], Process.alive?(wire.pid), do: Rpc.close!(wire)
        end
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end

  # Decodes topics as go-ethereum does: a list is read in order, and a null ends it as a match
  # for any topic.
  defp subscribe_answer(%{"params" => ["logs", filter]}) do
    if Enum.all?(filter["topics"] || [], &decodes?/1),
      do: {:answer, "logs-#{:erlang.phash2(filter)}"},
      else: {:error, -32_602, "invalid argument 1: invalid topic(s)"}
  end

  defp subscribe_answer(_request), do: {:answer, "harness-sub"}

  defp decodes?(nil), do: true

  defp decodes?(list) when is_list(list),
    do: list |> Enum.take_while(&(not is_nil(&1))) |> Enum.all?(&hash?/1)

  defp decodes?(topic), do: hash?(topic)

  defp hash?(topic), do: is_binary(topic) and topic =~ ~r/\A0x[0-9a-fA-F]{64}\z/

  defp logs_subscriptions(fleet) do
    Enum.filter(
      Fleet.drain(fleet),
      &match?(%{"method" => "eth_subscribe", "params" => ["logs", _]}, &1.request)
    )
  end

  defp topics(%{request: %{"params" => ["logs", filter]}}), do: filter["topics"]

  # Pinned, so an upstream refusal reaches the client without provider reselection.
  defp wire!(tenant, fleet) do
    path = "/ws/rpc/profile/#{tenant.profile}/provider/#{fleet.name}/31337"

    %{URI.parse(tenant.rpc_url) | scheme: "ws", path: path, query: nil}
    |> URI.to_string()
    |> Rpc.wire!()
  end

  defp subscribe(wire, topics, id) do
    Rpc.send!(wire, "eth_subscribe", ["logs", %{"topics" => topics}], id)
    frame(wire)
  end

  defp frame(wire) do
    reference = wire.reference
    assert_receive {:rpc_frame, ^reference, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  defp log(topics) do
    %{
      "address" => "0x" <> String.duplicate("aa", 20),
      "topics" => topics,
      "data" => "0x1234",
      "blockNumber" => "0x100",
      "blockHash" => "0x" <> String.duplicate("bb", 32),
      "transactionHash" => "0x" <> String.duplicate("cc", 32),
      "transactionIndex" => "0x0",
      "logIndex" => "0x0",
      "removed" => false
    }
  end
end
