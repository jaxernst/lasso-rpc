defmodule Lasso.Core.Request.ExecutionScope do
  @moduledoc false

  defmodule CallerGuard do
    @moduledoc false

    @enforce_keys [:caller_pid, :monitor_ref]
    defstruct @enforce_keys

    @type t :: %__MODULE__{caller_pid: pid(), monitor_ref: reference()}
  end

  @enforce_keys [:owner_pid]
  defstruct [:owner_pid, :caller_pid, :deadline_us]

  @opaque t :: %__MODULE__{
            owner_pid: pid(),
            caller_pid: pid() | nil,
            deadline_us: integer() | nil
          }

  @spec local(pid(), integer() | nil) :: t()
  def local(owner_pid \\ self(), deadline_us \\ nil) do
    validate_owner!(owner_pid)
    validate_deadline!(deadline_us)
    %__MODULE__{owner_pid: owner_pid, deadline_us: deadline_us}
  end

  @spec monitored(pid(), pid(), integer() | nil) :: t()
  def monitored(owner_pid, caller_pid, deadline_us \\ nil) do
    validate_owner!(owner_pid)
    validate_caller!(owner_pid, caller_pid)
    validate_deadline!(deadline_us)

    %__MODULE__{
      owner_pid: owner_pid,
      caller_pid: caller_pid,
      deadline_us: deadline_us
    }
  end

  @doc "Returns the shutdown bound for a dedicated request owner."
  @spec owner_shutdown_ms() :: pos_integer()
  def owner_shutdown_ms, do: 5_000

  @doc "Gives a dedicated request owner time to finish after its caller exits."
  @spec watch_caller(pid()) :: :ok
  def watch_caller(caller_pid) when is_pid(caller_pid) and caller_pid != self() do
    owner = self()

    # A link ignores a normal caller exit, and the owner can trap other exits.
    # Watch both lifetimes so cooperative cleanup can finish before we force an exit.
    spawn(fn ->
      caller_ref = Process.monitor(caller_pid)
      owner_ref = Process.monitor(owner)

      receive do
        {:DOWN, ^caller_ref, :process, ^caller_pid, _reason} ->
          await_owner_shutdown(owner, owner_ref)

        {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
          :ok
      end
    end)

    :ok
  end

  defp await_owner_shutdown(owner, owner_ref) do
    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :ok
    after
      owner_shutdown_ms() -> Process.exit(owner, :kill)
    end
  end

  @doc "Opens the scope and installs its single caller-liveness guard."
  @spec open(t()) :: CallerGuard.t() | nil
  def open(%__MODULE__{owner_pid: owner_pid} = scope) do
    if owner_pid != self() do
      raise ArgumentError, "execution scope must be opened by its owner process"
    end

    open_caller_guard(scope.caller_pid)
  end

  @doc "Closes the scope and retires its caller monitor without leaving mailbox residue."
  @spec close(CallerGuard.t() | nil) :: :ok
  def close(nil), do: :ok

  def close(%CallerGuard{monitor_ref: monitor_ref}) do
    Process.demonitor(monitor_ref, [:flush])
    :ok
  end

  @doc "Reports whether the guarded caller may still authorize work."
  @spec caller_alive?(CallerGuard.t() | nil) :: boolean()
  def caller_alive?(nil), do: true
  def caller_alive?(%CallerGuard{caller_pid: caller_pid}), do: Process.alive?(caller_pid)

  @doc "Returns the monitor owned by an opened scope, when present."
  @spec caller_monitor(CallerGuard.t() | nil) :: reference() | nil
  def caller_monitor(nil), do: nil
  def caller_monitor(%CallerGuard{monitor_ref: monitor_ref}), do: monitor_ref

  @doc "Returns the caller whose liveness bounds the request."
  @spec caller_pid(CallerGuard.t() | nil) :: pid() | nil
  def caller_pid(nil), do: nil
  def caller_pid(%CallerGuard{caller_pid: caller_pid}), do: caller_pid

  @doc "Returns the absolute request cutoff carried by the scope."
  @spec deadline_us(t()) :: integer() | nil
  def deadline_us(%__MODULE__{deadline_us: deadline_us}), do: deadline_us

  defp open_caller_guard(nil), do: nil

  defp open_caller_guard(caller_pid) do
    %CallerGuard{
      caller_pid: caller_pid,
      monitor_ref: Process.monitor(caller_pid)
    }
  end

  defp validate_owner!(owner_pid) when is_pid(owner_pid), do: :ok

  defp validate_owner!(_owner_pid) do
    raise ArgumentError, "execution scope owner must be a pid"
  end

  defp validate_caller!(owner_pid, caller_pid)
       when is_pid(caller_pid) and owner_pid != caller_pid,
       do: :ok

  defp validate_caller!(owner_pid, owner_pid) do
    raise ArgumentError, "monitored caller must differ from the execution owner"
  end

  defp validate_caller!(_owner_pid, _caller_pid) do
    raise ArgumentError, "execution scope caller must be a pid"
  end

  defp validate_deadline!(nil), do: :ok
  defp validate_deadline!(deadline_us) when is_integer(deadline_us), do: :ok

  defp validate_deadline!(_deadline_us) do
    raise ArgumentError, "execution scope deadline must be an absolute monotonic integer"
  end
end
