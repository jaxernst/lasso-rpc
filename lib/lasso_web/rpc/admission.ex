defmodule LassoWeb.RPC.Admission do
  @moduledoc """
  Optional host authorization for WebSocket upgrades, messages, and subscription delivery.

  Callbacks may only do local, non-blocking work. They must never link, trap exits,
  send exit signals, perform I/O, or call another process.
  """

  alias Lasso.JSONRPC.Error
  alias Lasso.RPC.HostHook

  @close_codes [1000, 1001, 1008, 1011, 1012, 1013]

  @type route :: %{
          required(:profile) => String.t(),
          required(:strategy) => atom() | nil,
          optional(:notify) => pid()
        }

  @doc """
  Authorizes an upgrade, one message, or one delivery. The message's scope and
  route apply to that message. Delivery receives the connection scope, and a delivery
  close takes the options of `LassoWeb.RPCSocket.close/3`.
  """
  @callback admit({:connect, map()}) ::
              {:ok, route(), term()}
              | {:error, Error.t() | {400..599, Plug.Conn.headers(), Error.t()}}
  @callback admit({:message, [String.t()], pos_integer(), term()}) ::
              {:ok, route(), term()} | {:error, Error.t()}
  @callback admit({:delivery, String.t(), term()}) ::
              :ok | {:close, String.t()} | {:close, String.t(), keyword()}

  @doc false
  def configured, do: Application.get_env(:lasso, :admission)

  @doc false
  def invoke(module, event) do
    phase = elem(event, 0)

    refusal =
      {:error,
       Error.new(-32_008, "Request admission unavailable", category: :local_capacity_rejection)}

    HostHook.run(
      fn ->
        result = module.admit(event)

        if valid?(phase, result),
          do: result,
          else: raise(ArgumentError, "invalid admission decision")
      end,
      [:lasso, :rpc, :admission, :hook],
      %{phase: phase},
      "RPC admission hook failed",
      refusal
    )
  end

  defp valid?(phase, {:ok, route, _}) when phase in [:connect, :message], do: valid_route?(route)

  defp valid?(:connect, {:error, {status, headers, %Error{}}}),
    do: status in 400..599 and is_list(headers)

  defp valid?(phase, {:error, %Error{}}), do: phase in [:message, :connect]
  defp valid?(:delivery, :ok), do: true
  defp valid?(:delivery, {:close, _}), do: true
  defp valid?(:delivery, {:close, _, opts}), do: valid_close_opts?(opts)
  defp valid?(_, _), do: false

  defp valid_route?(%{profile: profile, strategy: strategy}),
    do: is_binary(profile) and is_atom(strategy)

  defp valid_route?(_), do: false

  @doc false
  def valid_close_opts?(opts) when is_list(opts) do
    Enum.all?(opts, fn
      {:code, code} -> code in @close_codes or code in 3000..4999
      {:frame, frame} -> is_binary(frame) and String.valid?(frame)
      _ -> false
    end)
  end

  def valid_close_opts?(_opts), do: false
end
