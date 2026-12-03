defmodule Lasso.Test.Harness.SendCutoffRaceTest do
  use ExUnit.Case, async: false
  alias Lasso.Core.Transport.AttemptProtocol
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-2"]

  # An unregistered method carrying signed transaction bytes may be sent once.
  # Its single attempt gets 60% of the deadline, so an attempt that never sent
  # leaves time to fail over.
  @method "vendor_signed_submit"
  @signed "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"
  @indeterminate "Upstream dispatch outcome is indeterminate"
  @deadline_ms 1_000
  @offsets_us [-200_000, -2_000, -1_000, -500, -200, 0, 200, 500, 1_000, 2_000, 200_000]
  # Far enough from the cutoff that a loaded scheduler cannot move a send across it.
  @clear_of_cutoff_us 200_000
  @finch Lasso.RPC.Transport.HTTP.Client.Finch

  defmodule Race do
    @moduledoc false

    # `{:entry, url, offset_us}` holds an adapter's entry for `url`;
    # `{:gate, claim, offset_us}` holds the first attempt that asks for its send gate.
    def put(race), do: :persistent_term.put(__MODULE__, race)
    def clear, do: :persistent_term.erase(__MODULE__)

    # Holds the racing upstream's attempt until its own cutoff plus the offset.
    def wait(config, method, opts) do
      with {:entry, url, offset_us} <- :persistent_term.get(__MODULE__, nil),
           "vendor_signed_submit" <- method,
           true <- String.starts_with?(config[:url] || config[:http_url] || "", url) do
        until(deadline_us(opts) + offset_us)
      end
    end

    # Runs in the transport worker before the HTTP client marks its send started.
    def before_gate do
      with {:gate, claim, offset_us} <- :persistent_term.get(__MODULE__, nil),
           deadline_us when is_integer(deadline_us) <- AttemptProtocol.deadline_us(),
           :ok <- :atomics.compare_exchange(claim, 1, 0, 1) do
        until(deadline_us + offset_us)
      end
    end

    def until(target_us) do
      remaining = target_us - System.monotonic_time(:microsecond)

      cond do
        remaining > 2_000 ->
          Process.sleep(div(remaining - 1_000, 1_000))
          until(target_us)

        remaining > 0 ->
          until(target_us)

        true ->
          :ok
      end
    end

    defp deadline_us(opts) do
      case Keyword.get(opts, :attempt_dispatch) do
        %{deadline_us: deadline_us} -> deadline_us
        nil -> Keyword.fetch!(opts, :deadline_us)
      end
    end
  end

  defmodule LateFinch do
    @moduledoc false
    # The default adapter entered late: its own deferred gate decides whether the
    # send starts before the cutoff closes the attempt.
    @finch Lasso.RPC.Transport.HTTP.Client.Finch

    def deferred_dispatch?, do: true
    defdelegate prepare_provider(config), to: Lasso.RPC.Transport.HTTP.Client.Finch

    def request(config, method, params, opts) do
      Race.wait(config, method, opts)
      @finch.request(config, method, params, opts)
    end

    def request_prepared(config, prepared, opts) do
      Race.wait(config, prepared.method, opts)
      @finch.request_prepared(config, prepared, opts)
    end
  end

  defmodule PlainClient do
    @moduledoc false
    # A configured adapter that knows nothing of attempts: it reports no deferred
    # dispatch and writes whenever it gets to it.
    @finch Lasso.RPC.Transport.HTTP.Client.Finch

    def deferred_dispatch? do
      Race.before_gate()
      false
    end

    defdelegate prepare_provider(config), to: Lasso.RPC.Transport.HTTP.Client.Finch

    def request(config, method, params, opts) do
      Race.wait(config, method, opts)
      @finch.request(config, method, params, Keyword.delete(opts, :attempt_dispatch))
    end

    def request_prepared(config, prepared, opts) do
      Race.wait(config, prepared.method, opts)
      @finch.request_prepared(config, prepared, Keyword.delete(opts, :attempt_dispatch))
    end
  end

  setup do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, @method, @deadline_ms))

    on_exit(fn ->
      Race.clear()
      Application.put_env(:lasso, :method_timeouts, timeouts)
      Application.put_env(:lasso, :http_client, client)
    end)
  end

  test "a signed send racing its cutoff through the default adapter is sent at most once" do
    outcomes = sweep({:http, LateFinch})
    assert outcomes[-@clear_of_cutoff_us] == :sent_first
    assert outcomes[@clear_of_cutoff_us] == :failed_over
  end

  test "a signed send racing its cutoff through a configured adapter is sent at most once" do
    outcomes = sweep({:http, PlainClient})
    assert outcomes[-@clear_of_cutoff_us] == :sent_first
    refute :failed_over in Map.values(outcomes)
  end

  test "a signed send racing its cutoff over WebSocket is sent at most once" do
    outcomes = sweep(:ws)
    assert outcomes[-@clear_of_cutoff_us] == :sent_first
    refute :failed_over in Map.values(outcomes)
  end

  # A worker that reaches its send gate only after its own cutoff provably never
  # sent, so the request moves to the spare upstream on every path.
  test "a transport worker held before its send gate past its cutoff fails over once" do
    for path <- [{:http, @finch}, {:http, PlainClient}, :ws] do
      assert {path, sample(path, :before_gate)} == {path, :failed_over}
    end
  end

  defp sweep(path) do
    outcomes =
      for offset <- offsets(), into: %{}, do: {offset, sample(path, {:entry, offset})}

    if System.get_env("RACE_REPORT"),
      do: IO.puts("#{inspect(path)} #{inspect(Enum.sort(outcomes))}")

    outcomes
  end

  # Offsets near the cutoff race it. A trace differential compares two runs exactly, so it
  # takes only the offsets far enough from the cutoff to force one order each.
  defp offsets do
    if System.get_env("LASSO_DIFF_TRACE"),
      do: [-@clear_of_cutoff_us, @clear_of_cutoff_us],
      else: @offsets_us
  end

  defp sample(path, hold) do
    fleets = [first, second] = for n <- 1..2, do: Fleet.start!(self(), "race-#{n}")

    try do
      tenant = Tenant.open!(fleets, upstreams(path, fleets))

      try do
        Fleet.script(first, @method, [], {:respond, fn _ -> {:hold, make_ref()} end})
        Fleet.script(second, @method, [], {:answer, "0x1"})
        cursors = Enum.map(fleets, &length(Fleet.drain(&1)))
        accepted = Settle.listen([:lasso, :upstream_admission, :accepted])
        released = Settle.listen([:lasso, :upstream_admission, :released])
        body = submit(path, tenant, fleets, hold)
        # An attempt cut off before its adapter wrote may still write afterwards.
        Process.sleep(300)
        leases_returned(tenant, first, accepted, released)

        sends =
          Enum.zip(fleets, cursors)
          |> Enum.flat_map(fn {fleet, cursor} -> Fleet.drain(fleet) |> Enum.drop(cursor) end)
          |> Enum.filter(&(&1.request["method"] == @method))
          |> Enum.map(& &1.fleet)

        outcome(sends, body, first.name, second.name, {path, hold})
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The held upstream never answers, so an attempt granted a lease on it ends on its own
  # timer. Teardown waits for every such lease to come back, so none is reclaimed by the
  # tenant closing instead.
  defp leases_returned(tenant, fleet, accepted, released) do
    instance = instance(tenant, fleet)
    granted = granted(accepted, instance, 0)
    Settle.unlisten(accepted)

    for _ <- 1..granted//1,
        do: Settle.event(released, &(&1.upstream_instance_id == instance))

    Settle.unlisten(released)
  end

  defp granted(%{id: ref} = listener, instance, n) do
    receive do
      # A request budget's admission is reported as accepted too, with its reason.
      {:surface, ^ref, _event, _measurements, %{upstream_instance_id: ^instance} = metadata}
      when not is_map_key(metadata, :reason) ->
        granted(listener, instance, n + 1)

      {:surface, ^ref, _event, _measurements, _metadata} ->
        granted(listener, instance, n)
    after
      0 -> n
    end
  end

  defp upstreams(:ws, fleets),
    do: [providers: Map.new(fleets, &{&1.name, %{"ws_url" => &1.ws_url}})]

  defp upstreams(_http, _fleets), do: []

  defp submit({:http, adapter}, tenant, [first | _], {:entry, offset_us}) do
    Race.put({:entry, first.url, offset_us})
    http_call(tenant, adapter)
  end

  # Upstream admission runs in the default adapter before its send gate.
  defp submit({:http, @finch}, tenant, [first | _], :before_gate),
    do: hold_admission(tenant, first, fn -> http_call(tenant, @finch) end)

  defp submit({:http, PlainClient}, tenant, _fleets, :before_gate) do
    Race.put({:gate, :atomics.new(1, []), @clear_of_cutoff_us})
    http_call(tenant, PlainClient)
  end

  defp submit(:ws, tenant, [first | _] = fleets, {:entry, offset_us}) do
    [connection | _] = Enum.map(fleets, &connected!(tenant, &1))
    :ok = :sys.suspend(connection)

    call =
      try do
        call = Task.async(fn -> ws_call(tenant) end)
        Race.until(authorization_deadline(connection, first) + offset_us)
        call
      after
        :sys.resume(connection)
      end

    Task.await(call, 6_000).body
  end

  # Upstream admission runs in the WebSocket worker before its send gate.
  defp submit(:ws, tenant, [first | _] = fleets, :before_gate) do
    Enum.each(fleets, &connected!(tenant, &1))
    hold_admission(tenant, first, fn -> ws_call(tenant).body end)
  end

  # Holds every admission partition until the fleet's attempt is past its cutoff.
  defp hold_admission(tenant, fleet, submit) do
    instance = instance(tenant, fleet)
    partitions = admission_partitions()
    Enum.each(partitions, &:sys.suspend/1)

    call =
      try do
        call = Task.async(submit)
        Race.until(admission_deadline(partitions, instance) + @clear_of_cutoff_us)
        call
      after
        Enum.each(partitions, &:sys.resume/1)
      end

    Task.await(call, 6_000)
  end

  defp http_call(tenant, adapter) do
    Application.put_env(:lasso, :http_client, adapter)

    try do
      Rpc.call(tenant, @method, [@signed], receive_timeout: 5_000).body
    after
      Application.put_env(:lasso, :http_client, @finch)
      Race.clear()
    end
  end

  defp ws_call(tenant),
    do:
      Rpc.call(%{rpc_url: tenant.rpc_url <> "?transport=ws"}, @method, [@signed],
        receive_timeout: 5_000
      )

  defp instance(tenant, fleet),
    do: Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

  defp connected!(tenant, fleet, tries \\ 100) do
    instance = instance(tenant, fleet)

    case Registry.lookup(Lasso.Registry, {:ws_conn_instance, instance}) do
      [{pid, _}] when tries > 0 ->
        if Lasso.RPC.Transport.WebSocket.Connection.status(instance).connected,
          do: pid,
          else: retry_connected(tenant, fleet, tries)

      _ when tries > 0 ->
        retry_connected(tenant, fleet, tries)

      _ ->
        flunk("no connected WebSocket for #{fleet.name}")
    end
  end

  defp retry_connected(tenant, fleet, tries) do
    Process.sleep(50)
    connected!(tenant, fleet, tries - 1)
  end

  # The suspended connection holds the send's authorization call, which carries
  # the attempt's cutoff.
  defp authorization_deadline(connection, fleet) do
    await_message([connection], "the send never reached #{fleet.name}'s WebSocket", fn
      {:"$gen_call", _, {:authorize_transport, _, _, deadline_us, _}} -> deadline_us
      _ -> nil
    end)
  end

  # A suspended admission partition holds the worker's acquire call; the worker
  # carries its attempt's cutoff.
  defp admission_deadline(partitions, instance) do
    worker =
      await_message(partitions, "the send never asked for upstream admission", fn
        {:"$gen_call", _, {:acquire, _, ^instance, owner, %{tracked_attempt?: true}}} -> owner
        _ -> nil
      end)

    {:dictionary, dictionary} = Process.info(worker, :dictionary)

    Enum.find_value(dictionary, fn
      {_key, %AttemptProtocol.Context{deadline_us: deadline_us}} -> deadline_us
      _ -> nil
    end) || flunk("the admitted worker carries no attempt")
  end

  defp admission_partitions do
    for {_partition, pid, _type, _modules} <-
          PartitionSupervisor.which_children(Lasso.Core.Transport.UpstreamAdmission),
        do: pid
  end

  defp await_message(pids, failure, match, tries \\ 2_000) do
    found =
      Enum.find_value(pids, fn pid ->
        {:messages, messages} = Process.info(pid, :messages)
        Enum.find_value(messages, match)
      end)

    cond do
      found -> found
      tries > 0 -> Process.sleep(1) && await_message(pids, failure, match, tries - 1)
      true -> flunk(failure)
    end
  end

  defp outcome(sends, body, first, second, label) do
    case sends do
      [] ->
        assert %{"code" => -32_000, "message" => @indeterminate} = body["error"],
               inspect({label, body})

        :unsent

      [^first] ->
        assert body["error"]["message"] == @indeterminate, inspect({label, body})
        :sent_first

      [^second] ->
        assert body["result"] == "0x1", inspect({label, body})
        :failed_over

      extra ->
        flunk("#{inspect(label)} sent #{length(extra)} times: #{inspect({extra, body})}")
    end
  end
end
