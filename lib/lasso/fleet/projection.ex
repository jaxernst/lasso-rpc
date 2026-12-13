defmodule Lasso.Fleet.Projection do
  @moduledoc """
  Optional host projection of each prepared fleet.

  Configure `:lasso, :fleet_projection` with a module implementing this behaviour.
  The Publisher calls `build/1` once per build, after validation and before the
  build starts its first provider worker. The input holds facts Core already
  derived for that generation:

    * `:generation`, the route generation the build publishes as;
    * `:profiles`, each exact profile ID with its `:scope` and `:slug`;
    * `:instances`, each finalized instance ID with its `:chain_id`, the capacity
      `:targets` it serves, the `:ws_socket_id` of the physical socket it attaches
      to (or nil) and the profile IDs that reference it;
    * `:references`, each `{profile_id, chain_id, provider_id}` with its
      `:instance_id` and the document's `:provider` descriptor.

  `{:ok, projection}` attaches the immutable projection to that generation, and
  `{:error, reason}` rejects the build before any worker starts. A raise or an
  invalid return rejects it too, and `{:ok, nil}` is invalid: a nil projection
  means no builder is configured. Rebuilding or recovering a committed generation
  reuses its projection without calling `build/1`.

  The callback runs inside the Publisher with no deadline, so it must do only
  local, non-blocking work: a callback that blocks stalls every later publication,
  even after its push caller times out. The returned term must be immutable data;
  an ETS table, atomics reference or other mutable handle inside it is shared
  across generations.

  Core passes the projection as `facts.projection` to `Lasso.RPC.ProviderCapacity`.
  Each acquisition takes its channel and projection from one capture of the
  committed publication, and a failover that refreshes a stale plan takes both
  from the fresh capture. Work a request starts, such as a transaction
  confirmation, a stale-read hedge or a stream backfill read, makes its own
  acquisition under the publication current when it runs and is refused if that
  publication no longer holds its instance. A stream then replans the remaining
  range onto a current instance; with no current source the range waits until the
  stream's recovery deadline. A lease already held keeps the facts it was acquired
  with. A build may start a physical socket's workers before it commits, but the
  socket connects only once the committed publication holds it, and every connect,
  including a restart, acquires under that publication's projection. Without a
  configured builder, `facts.projection` is `nil`.

  Core keeps no table of projections. A generation's projection lives in its
  publication and in the captures of work still running under it, so it is
  reclaimed with them.
  """

  alias Lasso.RPC.HostHook

  @type input :: %{
          generation: non_neg_integer(),
          profiles: %{String.t() => %{scope: :system | String.t(), slug: String.t()}},
          instances: %{
            String.t() => %{
              chain_id: pos_integer(),
              targets: [Lasso.RPC.ProviderCapacity.target()],
              ws_socket_id: String.t() | nil,
              profiles: [String.t()]
            }
          },
          references: %{
            {String.t(), pos_integer(), String.t()} => %{instance_id: String.t(), provider: map()}
          }
        }

  @typedoc "A generation's projection, or nil without a builder."
  @type t :: term()

  @callback build(input()) :: {:ok, term()} | {:error, term()}

  @doc false
  @spec build(Lasso.Fleet.t(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def build(fleet, generation) do
    case Application.get_env(:lasso, :fleet_projection) do
      nil -> {:ok, nil}
      builder -> run(builder, fleet, generation)
    end
  end

  defp run(builder, fleet, generation) do
    HostHook.run(
      fn ->
        case builder.build(input(fleet, generation)) do
          {:ok, value} when not is_nil(value) -> {:ok, value}
          {:error, reason} -> {:error, {:projection_rejected, reason}}
        end
      end,
      [:lasso, :fleet, :projection],
      %{generation: generation},
      "Fleet projection hook failed",
      {:error, :projection_failed}
    )
  end

  defp input(fleet, generation) do
    %{
      generation: generation,
      profiles: Map.new(fleet.documents, &{&1.profile_id, %{scope: &1.scope, slug: &1.slug}}),
      instances:
        for {{:instance, id}, instance} <- fleet.rows, into: %{} do
          {id,
           %{
             chain_id: instance.chain_id,
             targets: targets(id, instance),
             ws_socket_id: instance.ws_socket_id,
             profiles: Map.fetch!(fleet.rows, {:instance_refs, id})
           }}
        end,
      references: references(fleet)
    }
  end

  defp references(fleet) do
    for {profile, chains} <- fleet.profiles,
        {chain, config} <- chains,
        provider <- config.providers,
        {:ok, id} <- [Map.fetch(fleet.rows, {:provider_instance_id, profile, chain, provider.id})],
        into: %{},
        do: {{profile, chain, provider.id}, %{instance_id: id, provider: provider}}
  end

  defp targets(id, instance) do
    for {transport, field} <- [http: :url, ws: :ws_url],
        is_binary(Map.get(instance, field)),
        do: {:instance, id, transport}
  end
end
