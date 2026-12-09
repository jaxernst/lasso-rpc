defmodule Lasso.Test.RequestTerminals do
  @moduledoc """
  Reads the request terminal a real request recorded, from its traced
  `RequestProjection.record_and_enqueue/7` call.

  Call `trace/0` in the test process before the request starts, then
  `recorded/1` with the request's returned context.
  """

  import ExUnit.Assertions, only: [flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Lasso.RPC.RequestProjection

  def trace do
    collector = spawn(fn -> collect(%{}) end)
    session = :trace.session_create(__MODULE__, collector, [])
    Code.ensure_loaded!(RequestProjection)
    1 = :trace.function(session, {RequestProjection, :record_and_enqueue, 7}, true, [])
    _traced = :trace.process(session, :all, true, [:call])
    Process.put(__MODULE__, collector)

    on_exit(fn ->
      :trace.session_destroy(session)
      Process.exit(collector, :kill)
    end)

    :ok
  end

  def recorded(%{request_id: request_id}) do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      1_000 -> flunk("trace messages were not delivered")
    end

    send(Process.get(__MODULE__), {:recorded, request_id, self()})

    receive do
      {:recorded, ^request_id, nil} -> flunk("request #{request_id} recorded no terminal")
      {:recorded, ^request_id, terminal} -> terminal
    after
      1_000 -> flunk("the terminal collector did not answer")
    end
  end

  defp collect(terminals) do
    receive do
      {:trace, _pid, :call, {RequestProjection, :record_and_enqueue, [terminal | _]}} ->
        collect(Map.put(terminals, terminal.request_id, terminal))

      {:recorded, request_id, observer} ->
        send(observer, {:recorded, request_id, Map.get(terminals, request_id)})
        collect(terminals)
    end
  end
end
