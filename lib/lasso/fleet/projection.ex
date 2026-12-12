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
      `:targets` it serves and the profile IDs that reference it;
    * `:references`, each `{profile_id, chain_id, provider_id}` with its
      `:instance_id` and the document's `:provider` descriptor.

  `{:ok, projection}` attaches the immutable projection to that generation, and
  `{:error, reason}` rejects the build before any worker starts. A raise or an
  invalid return rejects it too. The callback runs inside the Publisher, so it
  must do only local, non-blocking work.

  Core passes the projection as `facts.projection` to `Lasso.RPC.ProviderCapacity`.
  Routed requests and subscriptions use the generation they captured. An upstream
  WebSocket connection uses the generation that started it, then each later
  generation that publishes it. Without a configured builder, `facts.projection`
  is `nil`.

  Core keeps no table of projections. A generation's projection lives in its
  publication, its readers' captures and the connections it started, so it is
  reclaimed with them. Connections share one encoded copy per generation and
  decode it for each acquire.
  """

  alias Lasso.RPC.HostHook

  @type input :: %{
          generation: non_neg_integer(),
          profiles: %{String.t() => %{scope: :system | String.t(), slug: String.t()}},
          instances: %{
            String.t() => %{
              chain_id: pos_integer(),
              targets: [Lasso.RPC.ProviderCapacity.target()],
              profiles: [String.t()]
            }
          },
          references: %{
            {String.t(), pos_integer(), String.t()} => %{instance_id: String.t(), provider: map()}
          }
        }

  @typedoc "A generation's projection: the value readers capture and its shared encoding."
  @type t :: {term(), binary()} | nil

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
          {:ok, value} -> {:ok, {value, :erlang.term_to_binary(value)}}
          {:error, reason} -> {:error, {:projection_rejected, reason}}
        end
      end,
      [:lasso, :fleet, :projection],
      %{generation: generation},
      "Fleet projection hook failed",
      {:error, :projection_failed}
    )
  end

  @doc false
  @spec value(t()) :: term()
  def value({value, _encoded}), do: value
  def value(nil), do: nil

  @doc false
  @spec shared(t()) :: binary() | nil
  def shared({_value, encoded}), do: encoded
  def shared(nil), do: nil

  @doc false
  @spec decode(binary() | nil) :: term()
  def decode(nil), do: nil
  def decode(encoded), do: :erlang.binary_to_term(encoded)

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
             profiles: Map.fetch!(fleet.rows, {:instance_refs, id})
           }}
        end,
      references:
        for {{:provider_instance_id, profile, chain, provider_id}, id} <- fleet.rows,
            into: %{} do
          provider = Enum.find(fleet.profiles[profile][chain].providers, &(&1.id == provider_id))
          {{profile, chain, provider_id}, %{instance_id: id, provider: provider}}
        end
    }
  end

  defp targets(id, instance) do
    for {transport, field} <- [http: :url, ws: :ws_url],
        is_binary(Map.get(instance, field)),
        do: {:instance, id, transport}
  end
end
