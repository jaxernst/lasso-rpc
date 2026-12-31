defmodule Lasso.Fleet.Source.Core do
  @moduledoc false

  @behaviour Lasso.Fleet.Source
  use GenServer
  require Logger

  import Lasso.Config.ConfigStore,
    only: [
      get_chain: 2,
      get_profile: 1,
      list_chain_ids: 0,
      list_chains_for_profile: 1,
      list_profiles: 0,
      profile_content_published?: 1,
      published_fleet: 0,
      resolve: 2
    ]

  alias Lasso.Config.ConfigStore
  alias Lasso.Config.{Backend, ChainConfig, FileSchema}
  alias Lasso.Config.ChainConfig.Provider
  alias Lasso.Fleet
  alias Lasso.Fleet.{Document, Publisher, Source}

  @impl Lasso.Fleet.Source
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: ConfigStore)

  ## GenServer Implementation

  @impl true
  def init(opts) do
    # Profile loading happens after init; this process only tracks retry state.
    {backend_module, backend_config} = parse_backend_opts(opts)

    state = %{
      backend_module: backend_module,
      backend_config: backend_config,
      backend_state: nil,
      last_loaded: nil,
      retry_interval_ms:
        retry_opt(opts, :retry_interval_ms, :config_store_retry_interval_ms, 30_000),
      retry_timer: nil,
      retry_task_ref: nil,
      retry_task_snapshot: nil,
      db_degraded: false,
      runtime_dirty_profiles: MapSet.new()
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:load_all_profiles, _from, state) do
    case do_load_all_profiles(state) do
      {:ok, profiles, new_state} ->
        {:reply, {:ok, profiles}, leave_degraded_mode(new_state)}

      {:degraded, profiles, new_state} ->
        Logger.warning("Initial configuration load was degraded; scheduling retry")

        {:reply, {:ok, profiles}, schedule_retry(%{new_state | db_degraded: true})}

      {:error, reason} ->
        # Keep retrying boot-time load errors.
        Logger.error("Initial load failed: #{inspect(reason)}; scheduling retry")
        {:reply, {:error, reason}, schedule_retry(%{state | db_degraded: true})}
    end
  end

  @impl true
  def handle_call(:reload, _from, state) do
    case do_load_all_profiles(state, preserve_current_ets_on_degraded?: true) do
      {:ok, _profiles, new_state} ->
        {:reply, :ok, leave_degraded_mode(new_state)}

      {:degraded, _profiles, new_state} ->
        # Keep serving the last good snapshot and retry in the background.
        Logger.warning("Skipping degraded reload; preserving cached profiles")

        {:reply, {:error, :degraded}, schedule_retry(%{new_state | db_degraded: true})}

      {:error, reason} ->
        Logger.error("Failed to reload configuration: #{inspect(reason)}")
        {:reply, {:error, reason}, schedule_retry(%{state | db_degraded: true})}
    end
  end

  @impl true
  def handle_call({:ensure_profiles, specs}, _from, state) do
    specs = Enum.uniq_by(specs, & &1.profile_id)
    result = do_ensure_profiles(specs)

    state =
      Enum.reduce(specs, state, fn spec, acc ->
        if profile_content_published?(spec),
          do: mark_runtime_dirty(acc, spec.profile_id, :ok),
          else: acc
      end)

    {:reply, result, state}
  end

  @impl true
  def handle_call({:inject_profile, profile_spec}, _from, state) do
    reply = do_inject_profile(profile_spec)
    {:reply, reply, mark_runtime_dirty(state, profile_spec.profile_id, reply)}
  end

  @impl true
  def handle_call({:resolve_or_load, scope, slug}, _from, state) do
    {reply, new_state} = do_resolve_or_load(scope, slug, state)
    {:reply, reply, new_state}
  end

  @impl true
  def handle_call({:update_profile, profile_spec}, _from, state) do
    reply = do_update_profile(profile_spec)
    {:reply, reply, mark_runtime_dirty(state, profile_spec.profile_id, reply)}
  end

  @impl true
  def handle_call({:remove_profile, profile_id}, _from, state) do
    reply = do_remove_profile(profile_id)
    {:reply, reply, mark_runtime_dirty(state, profile_id, reply)}
  end

  @impl true
  def handle_call(
        {:register_provider_runtime, profile_id, chain_id, provider_attrs},
        _from,
        state
      ) do
    reply =
      publish_edit(fn documents ->
        with {:ok, %{chain_id: resolved_chain} = chain_config} <- get_chain(profile_id, chain_id),
             index = length(chain_config.providers) + 1,
             :ok <-
               FileSchema.validate_provider_shape(
                 provider_attrs,
                 profile_id,
                 resolved_chain,
                 index
               ),
             {:ok, provider_config} <- normalize_provider_config(provider_attrs),
             :ok <- validate_provider_not_exists(chain_config, provider_config.id),
             updated_chain <- add_provider_to_chain(chain_config, provider_config),
             :ok <- ChainConfig.validate_no_unresolved_placeholders(updated_chain),
             :ok <-
               FileSchema.validate_provider(
                 provider_config,
                 profile_id,
                 resolved_chain,
                 index
               ) do
          {:ok, put_runtime_chain(documents, profile_id, resolved_chain, updated_chain), nil}
        else
          {:error, :not_found} -> {:error, :chain_not_found}
          error -> error
        end
      end)

    {:reply, reply, mark_runtime_dirty(state, profile_id, reply)}
  end

  @impl true
  def handle_call(
        {:update_provider_runtime, profile, chain_id, id, expected, provider},
        _from,
        state
      ) do
    reply =
      publish_edit(fn documents ->
        with {:ok, chain} <- get_chain(profile, chain_id),
             true <- Enum.find(chain.providers, &(&1.id == id)) == expected do
          updated = %{
            chain
            | providers:
                Enum.map(chain.providers, fn existing ->
                  if existing.id == id, do: provider, else: existing
                end)
          }

          {:ok, put_runtime_chain(documents, profile, chain_id, updated), nil}
        else
          false -> {:error, :provider_changed}
          error -> error
        end
      end)

    {:reply, reply, mark_runtime_dirty(state, profile, reply)}
  end

  @impl true
  def handle_call(
        {:unregister_provider_runtime, profile_id, chain_id, provider_id},
        _from,
        state
      ) do
    reply =
      publish_edit(
        fn documents ->
          with {:ok, %{chain_id: resolved_chain} = chain_config} <-
                 get_chain(profile_id, chain_id),
               {:ok, updated_chain} <- remove_provider_from_chain(chain_config, provider_id) do
            {:ok, put_runtime_chain(documents, profile_id, resolved_chain, updated_chain), nil}
          else
            {:error, :not_found} -> {:error, :chain_not_found}
            error -> error
          end
        end,
        false
      )

    {:reply, reply, mark_runtime_dirty(state, profile_id, reply)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    profiles = list_profiles()
    chain_ids = list_chain_ids()

    total_providers =
      profiles
      |> Enum.flat_map(fn profile_id ->
        list_chains_for_profile(profile_id)
        |> Enum.map(fn chain_id -> {profile_id, chain_id} end)
      end)
      |> Enum.map(fn {profile_id, chain_id} ->
        case get_chain(profile_id, chain_id) do
          {:ok, config} -> length(config.providers)
          _ -> 0
        end
      end)
      |> Enum.sum()

    status = %{
      profiles_loaded: length(profiles),
      chains_loaded: length(chain_ids),
      total_providers: total_providers,
      last_loaded: state.last_loaded,
      backend: state.backend_module,
      runtime_reconcile_pending: Publisher.recovery_pending?()
    }

    {:reply, status, state}
  end

  # Degraded-mode recovery runs backend load in a Task so the GenServer mailbox
  # stays responsive. Snapshot bounds removals to avoid evicting profiles that
  # were injected while the Task was running.
  @impl true
  def handle_info({:timeout, timer, :retry_eager_load}, %{retry_timer: timer} = state) do
    state = %{state | retry_timer: nil}

    if state.retry_task_ref do
      # A prior retry task is still in flight; defer.
      Logger.debug("ConfigStore retry: prior retry task still running, re-scheduling")
      {:noreply, schedule_retry(state)}
    else
      case ensure_backend_initialized(state) do
        {:ok, backend_state} ->
          backend_module = state.backend_module

          task =
            Task.Supervisor.async_nolink(Source.Tasks, fn ->
              backend_module.load_all(backend_state)
            end)

          snapshot = current_profile_fingerprints()

          {:noreply,
           %{
             state
             | backend_state: backend_state,
               retry_task_ref: task.ref,
               retry_task_snapshot: snapshot
           }}

        {:error, reason} ->
          Logger.warning("ConfigStore retry: backend init failed, will retry: #{inspect(reason)}")
          {:noreply, schedule_retry(%{state | db_degraded: true})}
      end
    end
  end

  # A timer that was replaced or cancelled after it had already sent its message.
  def handle_info({:timeout, _timer, :retry_eager_load}, state), do: {:noreply, state}

  # Apply retry-task results as deltas against current ETS state.
  @impl true
  def handle_info({ref, result}, state) when ref == state.retry_task_ref do
    Process.demonitor(ref, [:flush])
    snapshot = state.retry_task_snapshot
    state = %{state | retry_task_ref: nil, retry_task_snapshot: nil}

    case result do
      {:ok, specs} ->
        case apply_retry_deltas(specs, snapshot, state.runtime_dirty_profiles) do
          :ok ->
            Logger.info("ConfigStore: retry succeeded, exiting degraded mode")

          {:error, _} ->
            Logger.warning("ConfigStore: backend recovered; runtime reconciliation pending")
        end

        {:noreply, %{state | db_degraded: false, last_loaded: DateTime.utc_now()}}

      {:degraded, _specs} ->
        Logger.debug("ConfigStore: retry still degraded, will retry")
        {:noreply, schedule_retry(state)}

      {:error, reason} ->
        Logger.warning("ConfigStore retry: backend error, will retry: #{inspect(reason)}")
        {:noreply, schedule_retry(state)}
    end
  end

  # Retry task crashed before completing; re-arm timer.
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when ref == state.retry_task_ref do
    Logger.warning("ConfigStore retry task crashed: #{inspect(reason)}")
    {:noreply, schedule_retry(%{state | retry_task_ref: nil, retry_task_snapshot: nil})}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  ## Private Functions

  # Inject a profile end-to-end.
  defp do_resolve_or_load(scope, slug, state) do
    case resolve_with_meta(scope, slug) do
      {:ok, _profile_id, _meta} = ok ->
        {ok, state}

      {:error, :not_found} ->
        case ensure_backend_initialized(state) do
          {:ok, backend_state} ->
            state = %{state | backend_state: backend_state}

            reply =
              case safe_backend_load(state.backend_module, backend_state, scope, slug) do
                {:ok, profile_spec} ->
                  case do_inject_profile(profile_spec) do
                    :ok -> resolve_with_meta(scope, slug)
                    {:error, reason} -> {:error, {:inject_failed, normalize_failure(reason)}}
                  end

                {:error, :not_found} ->
                  {:error, :not_found}

                {:error, {:load_failed, reason}} ->
                  {:error, {:load_failed, reason}}

                {:error, reason} ->
                  {:error, {:load_failed, normalize_failure(reason)}}
              end

            {reply, state}

          {:error, reason} ->
            {{:error, {:load_failed, reason}}, state}
        end
    end
  end

  defp safe_backend_load(backend_module, backend_state, _scope, slug) do
    backend_module.load(backend_state, slug)
  rescue
    e -> {:error, {:load_failed, normalize_failure(e)}}
  catch
    kind, reason -> {:error, {:load_failed, {kind, normalize_failure(reason)}}}
  end

  defp normalize_failure(reason) when is_atom(reason), do: reason
  defp normalize_failure(reason) when is_binary(reason), do: reason

  defp normalize_failure(%{__struct__: module} = reason) do
    if is_exception(reason) do
      {module, Exception.message(reason)}
    else
      inspect(reason)
    end
  end

  defp normalize_failure(reason), do: inspect(reason)

  defp do_ensure_profiles(specs) do
    result =
      Publisher.census(fn documents ->
        changed = Enum.reject(specs, &profile_content_published?/1)
        {accepted, failures} = accepted_profile_changes(changed, documents)
        profiles = Enum.map(specs, & &1.profile_id) -- Map.keys(failures)
        {:ok, merge_documents(documents, accepted), {{failures, accepted != []}, profiles}}
      end)

    with {publication, {failures, changed?}, verification} <- result,
         {:ok, runtime_failures} <- verification do
      if publication == :ok and changed?, do: notify_inject()
      failures = Map.merge(failures, runtime_failures)

      if map_size(failures) == 0,
        do: :ok,
        else: {:error, {:profile_publication_failed, failures}}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {:runtime_unavailable, {kind, normalize_failure(reason)}}}
  end

  defp accepted_profile_changes([], _), do: {[], %{}}

  defp accepted_profile_changes(specs, documents) do
    # Structural failures never trigger a full catalog validation for each
    # valid neighbour. Only shared catalog invariants need isolation.
    {valid, structural_failures} =
      Enum.reduce(specs, {[], %{}}, fn spec, {valid, failures} ->
        case validate_profile_spec(spec) do
          :ok -> {[spec | valid], failures}
          {:error, reason} -> {valid, Map.put(failures, spec.profile_id, reason)}
        end
      end)

    valid = Enum.reverse(valid)

    validation = if valid == [], do: :ok, else: validate_profile_batch(documents, valid)

    case validation do
      :ok ->
        {valid, structural_failures}

      {:error, _} ->
        Enum.reduce(valid, {[], structural_failures}, fn spec, {accepted, failures} ->
          case validate_profile_batch(documents, accepted ++ [spec]) do
            :ok ->
              {accepted ++ [spec], failures}

            {:error, reason} ->
              Logger.error("Profile runtime publication rejected", profile_id: spec.profile_id)
              {accepted, Map.put(failures, spec.profile_id, reason)}
          end
        end)
    end
  end

  defp publish_edit(edit, notify? \\ true) do
    case Publisher.mutate(edit) do
      {:ok, nil} ->
        if notify?, do: notify_inject()
        :ok

      {error, nil} ->
        error

      error ->
        error
    end
  end

  defp do_inject_profile(spec) do
    publish_edit(fn documents -> {:ok, merge_documents(documents, [spec]), nil} end)
  end

  defp do_update_profile(spec) do
    publish_edit(fn documents ->
      if Enum.any?(documents, &(&1.profile_id == spec.profile_id)),
        do: {:ok, merge_documents(documents, [spec]), nil},
        else: {:error, :profile_not_found}
    end)
  end

  defp do_remove_profile(profile_id) do
    publish_edit(fn documents ->
      case Enum.split_with(documents, &(&1.profile_id == profile_id)) do
        {[], _} -> {:error, :profile_not_found}
        {_, remaining} -> {:ok, remaining, nil}
      end
    end)
  end

  # A complete load leaves nothing for a retry to recover, so an armed timer is cancelled and
  # the result of a load already running is dropped, including one waiting in the mailbox.
  defp leave_degraded_mode(state) do
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)
    if state.retry_task_ref, do: drop_retry_result(state.retry_task_ref)

    %{
      state
      | retry_timer: nil,
        retry_task_ref: nil,
        retry_task_snapshot: nil,
        db_degraded: false,
        runtime_dirty_profiles: MapSet.new()
    }
  end

  defp drop_retry_result(ref) do
    Process.demonitor(ref, [:flush])

    receive do
      {^ref, _result} -> :ok
    after
      0 -> :ok
    end
  end

  # Schedule eager-load retry and spread retries across nodes with jitter.
  defp schedule_retry(%{retry_timer: prior, retry_interval_ms: ms} = state) do
    if prior, do: Process.cancel_timer(prior)
    delay = ms + jitter(ms)
    timer = :erlang.start_timer(delay, self(), :retry_eager_load)
    %{state | retry_timer: timer}
  end

  defp jitter(ms) do
    span = max(div(ms, 7), 1)
    :rand.uniform(2 * span) - span
  end

  # Apply a completed retry as deltas. Snapshot bounds removals so runtime
  # updates made while the backend read was running are preserved.
  defp apply_retry_deltas(loaded_specs, spawn_snapshot, runtime_dirty_profiles) do
    publish_edit(fn documents ->
      spawn_snapshot = spawn_snapshot || %{}
      spawn_ids = MapSet.new(Map.keys(spawn_snapshot))
      loaded_by_id = Map.new(loaded_specs, &{&1.profile_id, &1})
      loaded_ids = MapSet.new(Map.keys(loaded_by_id))

      current_ids = MapSet.new(documents, & &1.profile_id)
      current_fingerprints = fingerprints(documents)

      to_remove =
        spawn_ids
        |> MapSet.intersection(current_ids)
        |> MapSet.difference(loaded_ids)
        |> Enum.filter(fn profile_id ->
          not MapSet.member?(runtime_dirty_profiles, profile_id) and
            Map.get(current_fingerprints, profile_id) == Map.get(spawn_snapshot, profile_id)
        end)

      changed =
        Enum.filter(loaded_specs, fn spec ->
          not MapSet.member?(runtime_dirty_profiles, spec.profile_id) and
            (not MapSet.member?(current_ids, spec.profile_id) or
               Map.get(current_fingerprints, spec.profile_id) ==
                 Map.get(spawn_snapshot, spec.profile_id)) and
            not profile_content_published?(spec)
        end)

      {accepted, failures} = accepted_profile_changes(changed, documents)
      changed_ids = Enum.map(accepted, & &1.profile_id) ++ to_remove

      if changed_ids != [] do
        replacements = Map.new(accepted, &{&1.profile_id, &1})

        specs =
          documents
          |> Enum.reject(
            &(&1.profile_id in to_remove or Map.has_key?(replacements, &1.profile_id))
          )
          |> Kernel.++(accepted)

        {:ok, specs, nil}
      else
        if map_size(failures) == 0,
          do: {:ok, documents, nil},
          else: {:error, {:profile_publication_failed, failures}}
      end
    end)
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {:profile_publication_failed, {kind, normalize_failure(reason)}}}
  end

  defp current_profile_fingerprints, do: fingerprints(snapshot_profile_specs())
  defp fingerprints(specs), do: Map.new(specs, &{&1.profile_id, :erlang.phash2(&1)})

  # Resolution order: keyword option -> app env -> default.
  defp retry_opt(opts, _key, app_key, default) when is_binary(opts) do
    Application.get_env(:lasso, app_key, default)
  end

  defp retry_opt(opts, key, app_key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> Application.get_env(:lasso, app_key, default)
    end
  end

  defp parse_backend_opts(opts) when is_binary(opts) do
    # Legacy: single path string means use file backend
    {Lasso.Config.Backend.File,
     [
       profiles_dir: "config/profiles",
       legacy_config_path: opts
     ]}
  end

  defp parse_backend_opts(opts) when is_list(opts) do
    backend_module = Keyword.get(opts, :backend, Backend.backend_module())
    backend_config = Keyword.get(opts, :config, Backend.backend_config())
    {backend_module, backend_config}
  end

  defp parse_backend_opts(_opts) do
    {Backend.backend_module(), Backend.backend_config()}
  end

  defp do_load_all_profiles(state, opts \\ []) do
    preserve_current_ets_on_degraded? =
      Keyword.get(opts, :preserve_current_ets_on_degraded?, false)

    with {:ok, backend_state} <- ensure_backend_initialized(state) do
      case safe_backend_load_all(state.backend_module, backend_state) do
        {:ok, specs} ->
          finalize_validated_load(specs, state, backend_state, :ok)

        {:degraded, _specs} when preserve_current_ets_on_degraded? ->
          {:degraded, list_profiles(), %{state | backend_state: backend_state}}

        {:degraded, specs} ->
          finalize_validated_load(specs, state, backend_state, :degraded)

        {:error, _} = error ->
          error
      end
    end
  end

  defp finalize_validated_load(profile_specs, state, backend_state, result) do
    with :ok <- publish_documents(profile_specs, :reload) do
      {profile_ids, new_state} = finalize_load(profile_specs, state, backend_state)
      {result, profile_ids, new_state}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {:profile_publication_failed, {kind, normalize_failure(reason)}}}
  end

  defp finalize_load(documents, state, backend_state) do
    new_state = %{
      state
      | backend_state: backend_state,
        last_loaded: DateTime.utc_now()
    }

    profile_ids = Enum.map(documents, & &1.profile_id)
    Logger.info("Loaded #{length(profile_ids)} profiles: #{Enum.join(profile_ids, ", ")}")

    {profile_ids, new_state}
  end

  defp validate_profile_batch(documents, specs) do
    with {:ok, _fleet} <- build_fleet(merge_documents(documents, specs)), do: :ok
  end

  defp validate_profile_spec(spec),
    do: Fleet.validate_profile_spec(spec, Lasso.BlockPublication.Runtime.configured?())

  defp merge_documents(documents, specs) do
    overrides = MapSet.new(specs, & &1.profile_id)
    Enum.reject(documents, &MapSet.member?(overrides, &1.profile_id)) ++ specs
  end

  defp safe_backend_load_all(backend_module, backend_state) do
    backend_module.load_all(backend_state)
  rescue
    e -> {:error, {:load_failed, normalize_failure(e)}}
  catch
    kind, reason -> {:error, {:load_failed, {kind, normalize_failure(reason)}}}
  end

  defp ensure_backend_initialized(%{backend_state: nil} = state) do
    state.backend_module.init(state.backend_config)
  end

  defp ensure_backend_initialized(%{backend_state: backend_state}) do
    {:ok, backend_state}
  end

  defp build_fleet(documents), do: Source.build(documents)

  defp publish_documents(documents, mode) do
    Lasso.Fleet.Publisher.push_core(
      {:core, System.unique_integer([:monotonic, :positive]), documents},
      mode
    )
  end

  defp snapshot_profile_specs do
    case published_fleet() do
      %Fleet{documents: documents} -> documents
      nil -> []
    end
  end

  defp mark_runtime_dirty(state, profile_id, reply) do
    if reply == :ok or match?({:error, {:runtime_reconcile_pending, _}}, reply) do
      %{state | runtime_dirty_profiles: MapSet.put(state.runtime_dirty_profiles, profile_id)}
    else
      state
    end
  end

  defp resolve_with_meta(scope, slug) do
    with {:ok, profile_id} <- resolve(scope, slug),
         {:ok, meta} <- get_profile(profile_id) do
      {:ok, profile_id, meta}
    end
  end

  defp put_runtime_chain(documents, profile_id, chain_id, chain) do
    Enum.map(documents, fn
      %{profile_id: ^profile_id} = spec ->
        {name, _} = Enum.find(spec.chains, fn {_, config} -> config.chain_id == chain_id end)
        %{spec | chains: Map.put(spec.chains, name, chain)}

      spec ->
        spec
    end)
  end

  defp notify_inject do
    case Application.get_env(:lasso, :profile_inject_listener) do
      nil -> :ok
      mod -> mod.record_inject()
    end
  end

  # Normalization helpers

  defp normalize_provider_config(%Provider{} = provider), do: {:ok, provider}

  defp normalize_provider_config(attrs) do
    data = Lasso.Config.HistoryCompatibility.provider(attrs, nil)
    capabilities = Map.get(data, :capabilities, Map.get(data, "capabilities"))

    {:ok,
     data |> Document.stringify() |> Map.put("capabilities", capabilities) |> Document.provider()}
  rescue
    error in RuntimeError -> {:error, {:invalid_provider_config, Exception.message(error)}}
  catch
    {:invalid_profile_config, _, _} = reason -> {:error, reason}
  end

  defp validate_provider_not_exists(chain_config, provider_id) do
    if Enum.any?(chain_config.providers, &(&1.id == provider_id)) do
      {:error, :already_exists}
    else
      :ok
    end
  end

  defp add_provider_to_chain(chain_config, provider_config) do
    %{chain_config | providers: chain_config.providers ++ [provider_config]}
  end

  defp remove_provider_from_chain(chain_config, provider_id) do
    updated_providers = Enum.reject(chain_config.providers, &(&1.id == provider_id))

    if length(updated_providers) == length(chain_config.providers) do
      {:error, :provider_not_found}
    else
      {:ok, %{chain_config | providers: updated_providers}}
    end
  end
end
