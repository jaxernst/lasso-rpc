defmodule Lasso.Fleet.Source do
  @moduledoc """
  A source loads documents off the routing path and pushes a complete snapshot.

  A document can use the `:system` scope or an opaque host-supplied binary
  from 1 to 128 bytes. Hosts resolve a slug in the scope they authorize with
  `Lasso.Config.ConfigStore.resolve/2` before routing by profile ID.

  Hosts must never reuse a profile ID across scopes, even after withdrawal.
  Use a new ID when changing scopes. Changing the scope of a live ID returns
  `:profile_scope_changed`. If a host reuses a retired ID under another scope,
  requests admitted under the former scope fail closed.
  Validation errors leave the revision available for a corrected snapshot.

  Revisions are strictly increasing per source under Erlang term ordering.
  A successful reply acknowledges publication and retirement. A timeout leaves
  the caller without an acknowledgement and the Publisher may still finish.

  Withdrawal covers the attachment's consumers and any upstream subscription they alone
  held. A subscription already idle on an instance another profile still uses belongs to
  that instance for its 60-second grace period before periodic cleanup.
  """

  alias Lasso.Fleet.Publisher

  @type revision :: term()
  @type snapshot :: {source :: term(), revision(), documents :: [map()]}

  @callback start_link(keyword()) :: GenServer.on_start()

  @spec push(snapshot(), non_neg_integer()) :: :ok | {:error, term()}
  def push(snapshot, timeout \\ 10_000) when is_integer(timeout) and timeout >= 0 do
    Publisher.push(snapshot, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:publisher_unavailable, reason}}
  end

  @doc false
  @spec build([map()]) :: {:ok, Lasso.Fleet.t()} | {:error, term()}
  def build(documents) do
    with {:ok, fleet} <- Lasso.Fleet.build(%{documents: documents, global_publication?: true}),
         :ok <- validate_publication_mode(fleet) do
      {:ok, fleet}
    end
  end

  @doc false
  @spec validate_publication_mode(Lasso.Fleet.t()) ::
          :ok | {:error, :global_publication_unconfigured}
  def validate_publication_mode(fleet) do
    requires_global? =
      Enum.any?(fleet.profiles, fn {_profile, chains} ->
        Enum.any?(chains, fn {_id, chain} -> Map.get(chain, :head_policy) == "global" end)
      end)

    if requires_global? and not Lasso.BlockPublication.Runtime.configured?(),
      do: {:error, :global_publication_unconfigured},
      else: :ok
  end
end
