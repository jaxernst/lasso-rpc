defmodule Lasso.Test.BlockPublicationPeer do
  @moduledoc false
  alias Lasso.BlockPublication.{Block, Gate, Runtime}
  alias Lasso.JSONRPC.Quantity

  defmodule Journal do
    @behaviour Lasso.BlockPublication.Journal
    alias Lasso.BlockPublication.Postgres, as: Durable

    def list do
      available(fn ->
        with {:ok, rows} <- Durable.list() do
          {:ok, Enum.sort_by(rows, fn {_, publication} -> publication["phase"] != "disabled" end)}
        end
      end)
    end

    def changes(revisions) do
      Lasso.Test.BlockPublicationPeer.observe({:journal_changes, node(), Map.keys(revisions)})

      Process.sleep(:persistent_term.get({__MODULE__, :changes_delay_ms}, 0))
      blocked = :persistent_term.get({__MODULE__, :blocked_changes}, nil)

      revisions =
        if is_pid(blocked), do: Map.new(revisions, fn {key, _} -> {key, -1} end), else: revisions

      result =
        if :persistent_term.get({__MODULE__, :changes_available}, true),
          do: available(fn -> Durable.changes(revisions) end),
          else: {:error, :journal_unavailable}

      case blocked do
        owner when is_pid(owner) ->
          send(owner, {:journal_changes_waiting, node(), self(), result})

          receive do
            :continue -> result
          after
            30_000 -> {:error, :journal_unavailable}
          end

        _ ->
          result
      end
    end

    def ensure(key, members, age), do: available(fn -> Durable.ensure(key, members, age) end)

    def command(key, command) do
      Lasso.Test.BlockPublicationPeer.observe({:journal_command, node(), key, command})

      case {command, :persistent_term.get({__MODULE__, :blocked_history}, nil)} do
        {{:fence, _, _, _}, {keys, owner}} when is_map_key(keys, key) ->
          send(owner, {:fencing_history, self(), key})

          receive do
            :continue -> :ok
          end

        _ ->
          :ok
      end

      available(fn -> Durable.command(key, command) end)
    end

    def compare_and_apply(key, snapshot, command) do
      case {command, :persistent_term.get({__MODULE__, :blocked_closures}, nil)} do
        {{:closed, _, _, _}, owner} when is_pid(owner) ->
          send(owner, {:closure_waiting, node(), self(), key})

          receive do
            :continue -> available(fn -> Durable.compare_and_apply(key, snapshot, command) end)
          after
            30_000 -> {:error, :journal_unavailable}
          end

        _ ->
          available(fn -> Durable.compare_and_apply(key, snapshot, command) end)
      end
    end

    defp available(fun) do
      if :persistent_term.get({__MODULE__, :available}, true),
        do: fun.(),
        else: {:error, :journal_unavailable}
    end
  end

  def observe_commands(owner), do: :persistent_term.put({__MODULE__, :observer}, owner)

  def observe(event) do
    case :persistent_term.get({__MODULE__, :observer}, nil) do
      owner when is_pid(owner) -> send(owner, event)
      _ -> :ok
    end
  end

  def block_changes(owner), do: :persistent_term.put({Journal, :blocked_changes}, owner)

  def block_closures(owner), do: :persistent_term.put({Journal, :blocked_closures}, owner)

  # An inventory in flight schedules the next one when it ends, replacing this
  # delay, so the delay is set only once no inventory is running.
  def delay_reconciliation(delay_ms) do
    state =
      :sys.replace_state(Runtime, fn
        %{reconciliation: ref} = state when is_reference(ref) ->
          state

        state ->
          if state.timer, do: Process.cancel_timer(state.timer)

          receive do
            :reconcile -> :ok
          after
            0 -> :ok
          end

          observe({:reconciliation_delayed, node()})
          %{state | timer: Process.send_after(self(), :reconcile, delay_ms)}
      end)

    if is_reference(state.reconciliation) do
      Process.sleep(10)
      delay_reconciliation(delay_ms)
    else
      :ok
    end
  end

  def notifications_available(value) do
    :sys.replace_state(Runtime, fn state ->
      if value,
        do: Phoenix.PubSub.subscribe(Lasso.PubSub, "block_publication_commits"),
        else: Phoenix.PubSub.unsubscribe(Lasso.PubSub, "block_publication_commits")

      state
    end)

    :ok
  end

  def delay_changes(delay_ms), do: :persistent_term.put({Journal, :changes_delay_ms}, delay_ms)

  def changes_available(value), do: :persistent_term.put({Journal, :changes_available}, value)

  def journal_available(value), do: :persistent_term.put({Journal, :available}, value)

  def block_history(keys, owner),
    do: :persistent_term.put({Journal, :blocked_history}, {Map.from_keys(keys, true), owner})

  def configure(member, members, key, opts \\ []) do
    {node_id, opts} = Keyword.pop(opts, :node_id)
    Application.put_env(:lasso, :node_id, node_id || member)
    :persistent_term.put({Lasso.Cluster.Topology, :self_node_id}, node_id || member)
    set_height(key, 100)
    :ok = Supervisor.terminate_child(Lasso.Supervisor, Lasso.BlockPublication.Supervisor)

    Application.put_env(
      :lasso,
      :block_publication,
      Keyword.merge(
        [
          members: members,
          journal: Journal,
          probe: __MODULE__,
          interval_ms: 100,
          reconcile_interval_ms: 60_000
        ] ++ if(node_id, do: [member: member], else: []),
        opts
      )
    )

    {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, Lasso.BlockPublication.Supervisor)
    :ok
  end

  def set_height(key, height), do: :persistent_term.put({__MODULE__, key}, height)

  def set_anchor(key, hash), do: :persistent_term.put({__MODULE__, key, :anchor}, hash)

  def latest(key, _) do
    observe({:provider_probe, node(), key, :latest})
    {:ok, block(:persistent_term.get({__MODULE__, key})), nil}
  end

  def prepare(key, candidate, published, _) do
    observe({:provider_probe, node(), key, :prepare})

    if :persistent_term.get({__MODULE__, key}) >= candidate["height"] do
      {:ok,
       %{
         "block_hash" => candidate["hash"],
         "anchor_hash" =>
           :persistent_term.get({__MODULE__, key, :anchor}, published && published["hash"]),
         "provider_id" => "regional-fixture",
         "observed_at_ms" => System.system_time(:millisecond)
       }}
    else
      {:error, :provider_behind}
    end
  end

  def read(key) do
    case Gate.read(key) do
      {:ok, grant} -> {:ok, grant.block["height"]}
      other -> other
    end
  end

  def restart_worker do
    old_boot = Gate.boot()
    :ok = Supervisor.terminate_child(Lasso.Supervisor, Lasso.BlockPublication.Supervisor)
    {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, Lasso.BlockPublication.Supervisor)
    old_boot == Gate.boot()
  end

  def crash_worker do
    pid = Process.whereis(Runtime)
    Process.exit(pid, :kill)
    pid
  end

  def suspend, do: :sys.suspend(Runtime)

  def restart_application do
    old_boot = Gate.boot()
    :ok = Application.stop(:lasso)
    {:ok, _} = Application.ensure_all_started(:lasso)
    {old_boot, Gate.boot()}
  end

  def resume, do: :sys.resume(Runtime)

  def tracked?(key), do: Map.has_key?(:sys.get_state(Runtime).snapshots, key)

  def replay(key, publication) do
    send(Runtime, {make_ref(), {key, {:ok, publication}}})
    tracked?(key)
  end

  defp block(n) do
    header = %{
      "number" => Quantity.encode(n),
      "hash" => hash(n),
      "parentHash" => hash(n - 1),
      "timestamp" => Quantity.encode(System.system_time(:second)),
      "transactions" => []
    }

    {:ok, block} = Block.decode(header, System.system_time(:millisecond), 60_000)
    block
  end

  defp hash(n),
    do: ("0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")) |> String.downcase()
end
