defmodule LassoWeb.Plugs.PrepareRequest do
  @moduledoc """
  Records request timing and parses HTTP requests within Lasso's byte budget.

  Pass parser options such as `:parsers` and `:pass`. JSON uses Lasso's decoder.
  """

  @behaviour Plug

  alias LassoWeb.Plugs.{RequestByteBudget, RequestTimingPlug}

  @impl Plug
  def init(opts), do: RequestByteBudget.init(Keyword.put(opts, :json_decoder, Lasso.JSON.Decoder))

  @impl Plug
  def call(conn, opts) do
    conn
    |> RequestTimingPlug.call([])
    |> RequestByteBudget.call(opts)
  end
end
