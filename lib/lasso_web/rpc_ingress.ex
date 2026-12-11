defmodule LassoWeb.RPCIngress do
  @moduledoc """
  Mounts Lasso's JSON-RPC routes in a host's Phoenix router and endpoint.
  """

  @doc "Declares the HTTP routes, including batch, in the calling router."
  defmacro http_routes do
    quote do
      # Profile-aware RPC pipeline (resolves profile from URL or falls back to ProfileValidator.default_profile/0)
      pipeline :api_with_profile do
        plug(:accepts, ["json"])
        plug(LassoWeb.Plugs.ProfileResolverPlug)
        plug(LassoWeb.Plugs.ObservabilityPlug)
      end

      # HTTP JSON-RPC endpoints
      scope "/rpc", LassoWeb do
        pipe_through(:api_with_profile)

        # Legacy endpoints (no profile slug - fall back to ProfileValidator.default_profile/0)
        # Strategy-specific endpoints
        post("/fastest/:chain_id", RPCController, :rpc_fastest)
        post("/load-balanced/:chain_id", RPCController, :rpc_load_balanced)
        post("/round-robin/:chain_id", RPCController, :rpc_load_balanced)
        post("/balanced-fast/:chain_id", RPCController, :rpc_balanced_fast)
        post("/latency-weighted/:chain_id", RPCController, :rpc_balanced_fast)
        post("/priority/:chain_id", RPCController, :rpc_priority)

        # Provider override endpoints
        post("/provider/:provider_id/:chain_id", RPCController, :rpc_provider_override)
        post("/:chain_id/:provider_id", RPCController, :rpc_provider_override)

        # Base endpoint (catch-all for legacy routes)
        post("/:chain_id", RPCController, :rpc_base)

        # Profile-aware endpoints (explicit profile namespace in URL)
        scope "/profile/:profile" do
          # Strategy-specific endpoints
          post("/fastest/:chain_id", RPCController, :rpc_fastest)
          post("/load-balanced/:chain_id", RPCController, :rpc_load_balanced)
          post("/round-robin/:chain_id", RPCController, :rpc_load_balanced)
          post("/balanced-fast/:chain_id", RPCController, :rpc_balanced_fast)
          post("/latency-weighted/:chain_id", RPCController, :rpc_balanced_fast)
          post("/priority/:chain_id", RPCController, :rpc_priority)

          # Provider override endpoints
          post("/provider/:provider_id/:chain_id", RPCController, :rpc_provider_override)
          post("/:chain_id/:provider_id", RPCController, :rpc_provider_override)

          # Base endpoint (catch-all for profile-aware routes)
          post("/:chain_id", RPCController, :rpc_base)
        end
      end
    end
  end

  @rpc_strategies ~w(fastest load-balanced round-robin balanced-fast latency-weighted priority)
  @socket_options [
    websocket: [
      path: "",
      connect_info: [:peer_data, :x_headers, :uri],
      timeout: :timer.hours(2),
      compress: false,
      error_handler: {LassoWeb.RPCSocket, :connect_error, []}
    ],
    longpoll: false
  ]

  @doc "Declares the WebSocket routes in the calling endpoint."
  defmacro websocket_routes do
    quote bind_quoted: [
            strategies: @rpc_strategies,
            socket_options: Macro.escape(@socket_options)
          ] do
      # Phoenix matches socket declarations in reverse order. Declare generic
      # routes before routes with literal strategy and provider segments.
      # Legacy routes (without profile parameter) - use "public" profile

      # Alternative provider override format
      socket("/ws/rpc/:chain_id/:provider_id", LassoWeb.RPCSocket, socket_options)

      # Base WebSocket endpoint (less specific - single variable)
      socket("/ws/rpc/:chain_id", LassoWeb.RPCSocket, socket_options)

      # Strategy-specific WebSocket endpoints (compile-time generation - has strategy literals)
      for strategy <- strategies do
        socket("/ws/rpc/#{strategy}/:chain_id", LassoWeb.RPCSocket, socket_options)
      end

      # Provider override WebSocket endpoint
      socket("/ws/rpc/provider/:provider_id/:chain_id", LassoWeb.RPCSocket, socket_options)

      # Profile-aware routes (with profile parameter)

      # Profile-aware alternative provider override (three variables)
      socket(
        "/ws/rpc/profile/:profile/:chain_id/:provider_id",
        LassoWeb.RPCSocket,
        socket_options
      )

      # Profile-aware base WebSocket endpoint (two variables)
      socket("/ws/rpc/profile/:profile/:chain_id", LassoWeb.RPCSocket, socket_options)

      # Profile-aware strategy-specific endpoints (has profile + strategy literals)
      for strategy <- strategies do
        socket(
          "/ws/rpc/profile/:profile/#{strategy}/:chain_id",
          LassoWeb.RPCSocket,
          socket_options
        )
      end

      # Profile-aware provider override (has profile + "provider" literal)
      socket(
        "/ws/rpc/profile/:profile/provider/:provider_id/:chain_id",
        LassoWeb.RPCSocket,
        socket_options
      )
    end
  end
end
