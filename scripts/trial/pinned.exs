defmodule TrialPinned do
  @moduledoc false
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.Capacity

  def request(chain, encoded) do
    body = encoded |> Base.decode64!() |> Jason.decode!()

    options = %RequestOptions{
      profile: "trial",
      strategy: :priority,
      transport: :http,
      provider_override: "up1",
      failover_on_override: true,
      timeout_ms: 5_000
    }

    case RequestPipeline.execute_via_channels(chain, body["method"], body["params"], options) do
      {:ok, response, _ctx} ->
        Capacity.release(response, :consumed)
        IO.puts(response.raw_bytes)

      {:error, error, _ctx} ->
        IO.puts(Jason.encode!(%{error: inspect(error)}))
    end
  end
end
