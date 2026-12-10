defmodule Lasso.Providers.Catalog.Owner do
  @moduledoc false

  defdelegate start_link(opts), to: Lasso.Fleet.Publisher
  defdelegate rebuild(), to: Lasso.Fleet.Publisher

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end
end
