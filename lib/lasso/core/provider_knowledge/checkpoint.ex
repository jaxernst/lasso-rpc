defmodule Lasso.RPC.ProviderKnowledge.Checkpoint do
  @moduledoc false
  use GenServer
  require Logger

  alias Lasso.Core.{ProjectionDispatcher, ProjectionLane}
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.ProviderKnowledge.{Inventory, ReadModel, Snapshot}

  @filename "provider-knowledge.etf"
  @interval :timer.minutes(5)
  @max_age :timer.minutes(30)
  @max_bytes 4 * 1024 * 1024

  @spec children() :: [Supervisor.child_spec() | {module(), binary()}]
  def children do
    case Application.get_env(:lasso, :provider_knowledge_checkpoint_dir) do
      dir when is_binary(dir) -> [{__MODULE__, dir}]
      _ -> []
    end
  end

  @spec start_link(binary()) :: GenServer.on_start()
  def start_link(dir), do: GenServer.start_link(__MODULE__, dir)

  @impl true
  def init(dir) do
    Process.flag(:trap_exit, true)
    {:ok, Path.join(dir, @filename), {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, path) do
    restore(path)
    Process.send_after(self(), :checkpoint, @interval)
    {:noreply, path}
  end

  @impl true
  def handle_info(:checkpoint, path) do
    checkpoint(path)
    Process.send_after(self(), :checkpoint, @interval)
    {:noreply, path}
  end

  @impl true
  def terminate(:shutdown, path), do: checkpoint(path)
  def terminate(_reason, _path), do: :ok

  defp checkpoint(path) do
    started = System.monotonic_time(:microsecond)
    {:reductions, before} = Process.info(self(), :reductions)
    generation = Catalog.active_generation()
    image = %{epoch: 0, writer: "local", incarnation: <<0::64>>, revision: 0}

    with true <- Catalog.ready?(),
         {:ok, entries} <- encode_subjects(subjects(), image),
         true <- generation == Catalog.active_generation(),
         payload = :erlang.term_to_binary({1, System.system_time(:millisecond), entries}),
         true <- byte_size(payload) <= @max_bytes || {:error, :oversized},
         :ok <- write(path, payload) do
      {:reductions, after_write} = Process.info(self(), :reductions)
      elapsed = System.monotonic_time(:microsecond) - started

      Logger.debug(
        "Provider knowledge checkpoint wrote #{byte_size(payload)} bytes in #{elapsed} µs " <>
          "(#{after_write - before} reductions)"
      )
    else
      false ->
        :ok

      {:error, reason} ->
        Logger.warning("Provider knowledge checkpoint skipped: #{inspect(reason)}")
    end
  end

  defp encode_subjects(subjects, image) do
    Enum.reduce_while(subjects, {:ok, [], 0}, fn {{chain, subject} = key, target},
                                                 {:ok, entries, size} ->
      case ReadModel.snapshot_subject(subject, true) do
        [] ->
          {:cont, {:ok, entries, size}}

        rows ->
          case Snapshot.encode(target, image, rows, :checkpoint) do
            {:ok, payload, _omitted} ->
              entry = {key, payload}
              size = size + :erlang.external_size(entry)

              if size <= @max_bytes,
                do: {:cont, {:ok, [entry | entries], size}},
                else: {:halt, {:error, :oversized}}

            {:error, reason} ->
              Logger.warning("Provider knowledge checkpoint skipped chain #{chain}: #{reason}")
              {:cont, {:ok, entries, size}}
          end
      end
    end)
    |> case do
      {:ok, entries, _size} -> {:ok, entries}
      error -> error
    end
  end

  defp write(path, payload) do
    temp = path <> ".new"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temp, payload, [:binary]),
         :ok <- File.rename(temp, path) do
      :ok
    else
      error ->
        File.rm(temp)
        error
    end
  end

  defp restore(path) do
    generation = Catalog.active_generation()

    with {:ok, entries} <- read(path),
         true <- Catalog.ready?(),
         current <- subjects(),
         true <- generation == Catalog.active_generation() do
      restored =
        Enum.reduce(entries, 0, fn
          {key, payload}, count ->
            count + restore_subject(Map.get(current, key), payload, generation)

          _invalid, count ->
            count
        end)

      Logger.info("Provider knowledge checkpoint restored #{restored} subjects")
    else
      {:error, :enoent} -> :ok
      {:error, reason} -> Logger.warning("Provider knowledge restore skipped: #{inspect(reason)}")
      false -> :ok
    end
  end

  defp read(path) do
    with {:ok, %{type: :regular}} <- File.stat(path),
         {:ok, data} <- File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)) do
      decode(data)
    else
      {:ok, _} -> {:error, :invalid_file}
      {:error, _} = error -> error
    end
  end

  defp decode(data) when is_binary(data) and byte_size(data) > @max_bytes,
    do: {:error, :oversized}

  # The outer envelope is uncompressed. Each learner bundle has its own expansion bounds.
  defp decode(<<131, 104, 3, _::binary>> = data) do
    now = System.system_time(:millisecond)

    case :erlang.binary_to_term(data, [:safe, :used]) do
      {{1, written_at, entries}, used}
      when used == byte_size(data) and is_integer(written_at) and is_list(entries) ->
        if (now - written_at) in 0..@max_age, do: {:ok, entries}, else: {:error, :stale}

      _ ->
        {:error, :invalid_file}
    end
  rescue
    ArgumentError -> {:error, :invalid_file}
  end

  defp decode({:error, _} = error), do: error
  defp decode(_), do: {:error, :invalid_file}

  defp restore_subject(nil, _payload, _generation), do: 0

  # Decode on the checkpoint worker. Only the bounded local write shares the
  # feedback lane, so it cannot race a live read-modify-write on the same key.
  defp restore_subject(target, payload, generation) do
    with {status, %{epoch: 0, rows: [_ | _] = rows}} when status in [:ok, :incomplete] <-
           Snapshot.decode(payload, target, :local_checkpoint),
         {:ok, lane} <-
           ProjectionDispatcher.lane(Lasso.ExecutionProjectionDispatcher, :learned_feedback),
         :ok <-
           ProjectionLane.run_on_worker(lane, fn ->
             if Catalog.active_generation() == generation do
               ReadModel.restore_local(rows, true)
             else
               :skipped
             end
           end) do
      1
    else
      _ -> 0
    end
  catch
    :exit, _ -> 0
  end

  defp subjects do
    Map.new(Inventory.targets(), fn {_, chain, subject} = target ->
      {{chain, subject}, target}
    end)
  end
end
