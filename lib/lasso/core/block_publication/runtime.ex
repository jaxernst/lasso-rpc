defmodule Lasso.BlockPublication.Runtime do
  @moduledoc """
  Background journal reconciliation and regional preparation. PubSub carries
  committed journal results; only the durable journal authorizes serving grants.
  Commits announce themselves, and reconciliation recovers missed
  announcements: every progress tick while any scope is managed, and every
  `reconcile_interval_ms` (by default the same tick) while none is.
  """
  use GenServer
  require Logger
  alias Lasso.BlockPublication.{Block, Gate, Probe, Publication}
  alias Lasso.Config.ConfigStore
  alias Lasso.RPC.HeadPolicy

  @commit_topic "block_publication_commits"
  @invalidation_topic "block_publications"

  @doc "PubSub topic and message that wake reconciliation after a journal commit."
  @spec wake() :: {String.t(), :publication_changed}
  def wake, do: {@commit_topic, :publication_changed}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec configured?() :: boolean()
  def configured?,
    do: Application.get_env(:lasso, :block_publication, [])[:members] not in [nil, []]

  @doc "Announces a journal commit made outside this runtime to every node."
  @spec announce({String.t(), pos_integer()}, term()) :: term()
  def announce(key, {:ok, %{} = _publication} = result), do: notify_commit(key, result)
  def announce(_key, result), do: result

  @spec quiesce(pos_integer()) :: :ok | {:error, term()}
  def quiesce(timeout \\ 30_000) when is_integer(timeout) and timeout > 0 do
    Gate.retire()
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(__MODULE__, {:quiesce, deadline}, timeout + 1_000)
  end

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:lasso, :block_publication, []), opts)
    members = Keyword.get(config, :members, [])
    member = member(config)
    interval = Keyword.get(config, :interval_ms, 1_000)

    state = %{
      members: members,
      member: member,
      journal: Keyword.get(config, :journal),
      probe: Keyword.get(config, :probe, Probe),
      interval: interval,
      reconcile_interval: Keyword.get(config, :reconcile_interval_ms, interval),
      tasks: %{},
      closure_tasks: %{},
      reconciliation: nil,
      reconciliation_started: nil,
      snapshots: %{},
      timer: nil,
      next_probe: %{},
      next_join: %{},
      retired: Gate.retired?(),
      urgent: false,
      unlisted: MapSet.new()
    }

    if members == [] and is_nil(state.journal) do
      Gate.bootstrapped()
      {:ok, state}
    else
      unless is_atom(state.journal) and not is_nil(state.journal),
        do: raise(ArgumentError, "block publication requires a durable journal adapter")

      Phoenix.PubSub.subscribe(Lasso.PubSub, @commit_topic)
      Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.config_profile_changes())
      send(self(), :reconcile)
      Process.send_after(self(), :progress, state.interval)
      {:ok, state}
    end
  end

  @impl true
  def handle_call({:quiesce, deadline}, _from, state) when is_integer(deadline) do
    Gate.retire()

    Enum.each(Map.merge(state.tasks, state.closure_tasks), fn {ref, _} ->
      Process.demonitor(ref, [:flush])
    end)

    if state.reconciliation, do: Process.demonitor(state.reconciliation, [:flush])
    state = %{state | retired: true}

    result = fence_before_deadline(state, deadline)

    {:reply, result, state}
  end

  defp fence_before_deadline(%{journal: nil}, _deadline), do: :ok

  # Elixir 1.18/OTP 28 infers the supervisor's task reference as a plain reference
  # instead of the opaque Task.ref() accepted by Task.yield/2.
  @dialyzer {:no_opaque, fence_before_deadline: 2}
  defp fence_before_deadline(state, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      {:error, :shutdown_timeout}
    else
      task =
        Task.Supervisor.async_nolink(Lasso.BlockPublication.TaskSupervisor, fn ->
          fence_serving_boots(state)
        end)

      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, _} -> {:error, :journal_unavailable}
        nil -> {:error, :shutdown_timeout}
      end
    end
  end

  defp fence_serving_boots(state) do
    for {key, publication} <- state.snapshots,
        publication["members"][state.member] == Gate.boot(),
        do: fence_boot(state, key)

    # Retry failed snapshot fences and discover bindings after a worker restart.
    with {:ok, publications} <- state.journal.list() do
      publications =
        Enum.sort_by(publications, fn {_, publication} -> publication["phase"] == "disabled" end)

      results =
        for {key, p} <- publications,
            p["members"][state.member] == Gate.boot(),
            do: fence_boot(state, key)

      if Enum.all?(results, &match?({:ok, _}, &1)),
        do: :ok,
        else: {:error, :journal_unavailable}
    end
  end

  defp fence_boot(state, key) do
    notify_commit(
      key,
      state.journal.command(
        key,
        {:fence, state.member, Gate.boot(), "Runtime permanently closed its serving gate"}
      )
    )
  end

  # An inventory already in flight may predate the change that asked for this
  # reconciliation; its completion schedules the next one and keeps urgency.
  @impl true
  def handle_info(:reconcile, %{reconciliation: ref} = state) when is_reference(ref) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {:noreply, %{state | timer: nil}}
  end

  def handle_info(:reconcile, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    state = state |> reconcile() |> progress_snapshots()

    {:noreply,
     %{
       state
       | timer: Process.send_after(self(), :reconcile, reconcile_delay(state)),
         urgent: false
     }}
  end

  def handle_info(:progress, state) do
    Process.send_after(self(), :progress, state.interval)
    {:noreply, progress_snapshots(state)}
  end

  def handle_info(:publication_changed, state) do
    # Coalesce bursts of journal updates into one local reconciliation.
    if state.urgent do
      {:noreply, state}
    else
      if state.timer, do: Process.cancel_timer(state.timer)
      {:noreply, %{state | timer: Process.send_after(self(), :reconcile, 10), urgent: true}}
    end
  end

  # A fleet push is broadcast after its profiles are installed, so the
  # reconciliation it wakes reads the new configuration.
  def handle_info({:fleet_updated, _view}, state),
    do: handle_info(:publication_changed, state)

  def handle_info({:publication_committed, key, publication}, state) do
    {:noreply, state |> install(key, publication) |> advance(key)}
  end

  def handle_info({ref, {:inventory, result}}, %{reconciliation: ref} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = %{state | reconciliation: nil}

    state =
      case result do
        {:ok, publications} ->
          state =
            Enum.reduce(publications, state, fn {key, publication}, acc ->
              install(acc, key, publication)
            end)

          Gate.bootstrapped()
          schedule_reconcile(state, reconcile_delay(state))

        {:error, _} ->
          schedule_reconcile(state, state.interval)
      end

    {:noreply, progress_snapshots(state)}
  end

  def handle_info({ref, {key, result}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = finish_task(state, ref)

    state =
      case result do
        {:ok, publication} ->
          state |> install(key, publication) |> advance(key)

        {:error, {:stale_revision, attempted_revision}} ->
          case Map.get(state.snapshots, key) do
            %{"revision" => current} when current > attempted_revision ->
              advance(state, key)

            _ ->
              send(self(), :publication_changed)
              state
          end

        {:error, :stale_revision} ->
          send(self(), :publication_changed)
          state

        _ ->
          state
      end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state) do
    if reason != :normal,
      do: Logger.warning("Block publication background task failed: #{inspect(reason)}")

    if ref == state.reconciliation,
      do: {:noreply, state |> finish_task(ref) |> schedule_reconcile(state.interval)},
      else: {:noreply, finish_task(state, ref)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A fleet view carries provider URLs, which can hold credentials; crash reports
  # and `:sys.get_status/1` show only that one arrived.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:message, &redact/1)
    |> Map.replace_lazy(:queue, &Enum.map(&1, fn message -> redact(message) end))
  end

  defp redact({:fleet_updated, _view}), do: {:fleet_updated, :redacted}
  defp redact(message), do: message

  defp reconcile_delay(%{snapshots: snapshots} = state) when map_size(snapshots) == 0,
    do: state.reconcile_interval

  defp reconcile_delay(state), do: state.interval

  # Inventories start a delay apart, measured from the previous start and chosen
  # once it finishes, when the managed scopes are known; one slower than the
  # delay is followed at once. A failed inventory retries on the progress
  # cadence, and a change announced during one reruns it at once.
  defp schedule_reconcile(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    elapsed = System.monotonic_time(:millisecond) - state.reconciliation_started
    delay = if state.urgent, do: 10, else: max(delay - elapsed, 0)
    %{state | timer: Process.send_after(self(), :reconcile, delay)}
  end

  defp reconcile(%{retired: true} = state), do: state

  defp reconcile(state) do
    revisions =
      Map.new(state.snapshots, fn {key, publication} -> {key, publication["revision"]} end)

    task =
      Task.Supervisor.async_nolink(Lasso.BlockPublication.TaskSupervisor, fn ->
        ensure_configured_scopes(state)
        {:inventory, state.journal.changes(revisions)}
      end)

    %{
      state
      | reconciliation: task.ref,
        reconciliation_started: System.monotonic_time(:millisecond)
    }
  end

  defp progress_snapshots(state) do
    state.snapshots
    |> Enum.sort_by(fn {key, _} ->
      case Map.fetch(state.next_probe, key) do
        :error -> {0, 0, key}
        {:ok, next_probe} -> {1, next_probe, key}
      end
    end)
    |> Enum.reduce(state, fn {key, publication}, acc ->
      progress(acc, key, publication)
    end)
  end

  # A node ensures and announces each global scope it has not installed. The
  # announcement also installs a disabled scope, which inventories omit for a
  # node that never knew it; once installed, a scope is neither ensured nor
  # announced again by this boot.
  defp ensure_configured_scopes(state) do
    for profile <- ConfigStore.list_profiles(),
        state.members != [],
        chain_id <- ConfigStore.list_chains_for_profile(profile),
        {:ok, %{head_policy: "global"} = chain} <- [ConfigStore.get_chain(profile, chain_id)],
        not Gate.managed?({profile, chain_id}) do
      key = {profile, chain_id}
      notify_commit(key, state.journal.ensure(key, state.members, max_age(chain.block_time_ms)))
    end
  end

  defp install(state, key, publication) do
    if publication["revision"] < Gate.revision(key) do
      state
    else
      Gate.install(key, publication, state.member)

      if publication["phase"] == "disabled" do
        HeadPolicy.release_local(key, publication["published"])

        %{
          state
          | snapshots: Map.delete(state.snapshots, key),
            next_probe: Map.delete(state.next_probe, key),
            next_join: Map.delete(state.next_join, key)
        }
      else
        %{state | snapshots: Map.put(state.snapshots, key, publication)}
      end
    end
  end

  defp advance(state, key) do
    case Map.fetch(state.snapshots, key) do
      {:ok, publication} -> progress(state, key, publication)
      :error -> state
    end
  end

  defp member(config) do
    case Keyword.get(config, :member) do
      nil ->
        Lasso.Cluster.Topology.self_node_id()

      member when is_binary(member) and member != "" ->
        member

      other ->
        raise ArgumentError,
              "block publication member must be a non-empty string, got: #{inspect(other)}"
    end
  end

  # A runtime whose member a scope's durable roster lacks can never join it; say so once.
  defp unlisted(state, key) do
    if MapSet.member?(state.unlisted, key) do
      state
    else
      Logger.error(
        "Block publication member #{state.member} is not in the roster of #{inspect(key)} and cannot join it"
      )

      %{state | unlisted: MapSet.put(state.unlisted, key)}
    end
  end

  defp progress(state, key, publication) do
    boot = Gate.boot()
    member = state.member
    worker = %{journal: state.journal, probe: state.probe}

    cond do
      state.retired ->
        state

      publication["phase"] == "disabled" ->
        state

      not Map.has_key?(publication["members"], member) ->
        unlisted(state, key)

      publication["members"][member] == nil ->
        join(state, key, boot)

      publication["members"][member] != boot ->
        state

      publication["phase"] in ["closing", "disabling"] and publication["closed"][member] != boot ->
        # install/3 has synchronously closed the gate before this durable ACK.
        acknowledge_closure(state, key, {:closed, publication["epoch"], member, boot})

      map_size(state.tasks) >= 4 or key in Map.values(state.tasks) ->
        state

      Map.get(state.next_probe, key, System.monotonic_time(:millisecond)) >
          System.monotonic_time(:millisecond) ->
        state

      publication["phase"] == "preparing" ->
        floor = HeadPolicy.fence_local(key)

        task(state, key, fn -> prepare(worker, key, publication, member, boot, floor) end)

      publication["phase"] == "active" ->
        task(state, key, fn ->
          candidate =
            if not is_nil(publication["published"]) and
                 publication["active_members"] != publication["members"] and
                 publication["published"]["height"] >= publication["minimum_height"] and
                 Block.fresh?(
                   publication["published"]["timestamp_ms"],
                   System.system_time(:millisecond),
                   publication["max_age_ms"]
                 ) == :ok,
               do: {:ok, publication["published"], nil},
               else: worker.probe.latest(key, publication["max_age_ms"])

          with {:ok, block, _} <- candidate,
               proposal = {:propose, member, boot, block},
               {:ok, _} <- Publication.apply(publication, proposal) do
            publish_command(worker, key, proposal)
          end
        end)

      true ->
        state
    end
  end

  defp prepare(worker, key, publication, member, boot, floor) do
    candidate = publication["candidate"]

    if Block.fresh?(
         candidate["timestamp_ms"],
         System.system_time(:millisecond),
         publication["max_age_ms"]
       ) == :ok do
      with {:ok, evidence} <-
             worker.probe.prepare(
               key,
               candidate,
               publication["published"],
               publication["max_age_ms"]
             ) do
        evidence = Map.put(evidence, "minimum_height", floor || 0)

        previous = Map.get(publication["ready"], member, %{})

        if Map.delete(evidence, "observed_at_ms") != Map.delete(previous, "observed_at_ms") do
          publish_command(
            worker,
            key,
            {:ready, publication["epoch"], member, boot, evidence}
          )
        end
      end
    else
      publish_command(worker, key, {:abort, publication["epoch"]})
    end
  end

  # Closure writes have independent slots so provider probes cannot delay the barrier.
  defp acknowledge_closure(state, key, command) do
    if map_size(state.closure_tasks) >= 4 or key in Map.values(state.closure_tasks) do
      state
    else
      journal = state.journal
      snapshot = Map.fetch!(state.snapshots, key)

      task =
        Task.Supervisor.async_nolink(Lasso.BlockPublication.TaskSupervisor, fn ->
          result =
            case apply_command(journal, key, snapshot, command) do
              {:error, :stale_revision} -> {:error, {:stale_revision, snapshot["revision"]}}
              result -> result
            end

          {key, result}
        end)

      %{state | closure_tasks: Map.put(state.closure_tasks, task.ref, key)}
    end
  end

  defp finish_task(state, ref) do
    %{
      state
      | tasks: Map.delete(state.tasks, ref),
        closure_tasks: Map.delete(state.closure_tasks, ref),
        reconciliation: if(state.reconciliation == ref, do: nil, else: state.reconciliation)
    }
  end

  # Progress runs on every tick, inventory and announcement, so a join that
  # fails for any reason but a stale read waits half a tick before its next try.
  defp join(state, key, boot) do
    now = System.monotonic_time(:millisecond)

    if Map.get(state.next_join, key, now) > now do
      state
    else
      floor = HeadPolicy.fence_local(key)
      join = {:join, state.member, boot, floor}

      case apply_command(state.journal, key, Map.fetch!(state.snapshots, key), join) do
        {:ok, publication} ->
          install(state, key, publication)

        {:error, :stale_revision} ->
          send(self(), :publication_changed)
          state

        _ ->
          %{state | next_join: Map.put(state.next_join, key, now + div(state.interval, 2))}
      end
    end
  end

  defp apply_command(journal, key, snapshot, command) do
    result =
      if function_exported?(journal, :compare_and_apply, 3),
        do: journal.compare_and_apply(key, snapshot, command),
        else: journal.command(key, command)

    notify_commit(key, result)
  end

  defp publish_command(state, key, cmd) do
    result = state.journal.command(key, cmd)

    notify_commit(key, result)
  end

  defp notify_commit(key, {:ok, publication} = result) do
    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      @commit_topic,
      {:publication_committed, key, publication}
    )

    Phoenix.PubSub.broadcast(Lasso.PubSub, @invalidation_topic, :publication_changed)
    result
  end

  defp notify_commit(_key, result), do: result

  defp task(state, key, fun) do
    task =
      Task.Supervisor.async_nolink(Lasso.BlockPublication.TaskSupervisor, fn -> {key, fun.()} end)

    %{
      state
      | tasks: Map.put(state.tasks, task.ref, key),
        next_probe:
          Map.put(state.next_probe, key, System.monotonic_time(:millisecond) + state.interval)
    }
  end

  @spec max_age(term()) :: pos_integer()
  def max_age(block_time) when is_integer(block_time) and block_time > 0,
    do: max(60_000, 4 * block_time)

  def max_age(_), do: 60_000
end
