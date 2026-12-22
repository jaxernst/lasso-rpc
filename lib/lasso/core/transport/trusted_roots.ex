defmodule Lasso.Core.Transport.TrustedRoots do
  @moduledoc """
  The operating system's root certificates, without the ones that do not decode.

  Without a `:partial_chain` option, Mint decodes every configured root with
  `:public_key.pkix_decode_cert/2` before each TLS connect, so one root it cannot
  decode fails every connect. Some operating system stores carry such a root, for
  example one installed by device management. Lasso decodes the store once and
  gives Mint a `:partial_chain` function over the roots that decode. Mint still
  hands ssl the store from `:public_key.cacerts_get/0`, already decoded.

  The option is a remote function capture, so connection options that Finch
  copies on every checkout stay small. When the operating system store is
  unavailable or none of its roots decode, no option is set and Mint keeps its
  own default.
  """

  require Logger

  @key {__MODULE__, :roots}

  @spec transport_opts() :: keyword()
  def transport_opts do
    case loaded() do
      {[], _decoded} -> []
      _loaded -> [partial_chain: &__MODULE__.partial_chain/1]
    end
  end

  @doc "The operating system's root certificates that decode."
  @spec roots() :: [:public_key.combined_cert()]
  def roots, do: elem(loaded(), 0)

  @doc false
  @spec partial_chain([:public_key.der_encoded()]) :: term()
  def partial_chain(certs) do
    {_roots, decoded} = loaded()
    Mint.Core.Transport.SSL.partial_chain(decoded, certs)
  end

  defp loaded do
    case :persistent_term.get(@key, nil) do
      nil -> load()
      loaded -> loaded
    end
  end

  defp load do
    all = :public_key.cacerts_get()
    decoded = Enum.flat_map(all, &decode/1)
    loaded = {Enum.map(decoded, &elem(&1, 0)), Enum.map(decoded, &elem(&1, 1))}

    case length(all) - length(decoded) do
      0 ->
        :ok

      dropped ->
        Logger.warning("Ignoring #{dropped} operating system TLS root(s) that do not decode")
    end

    :persistent_term.put(@key, loaded)
    loaded
  rescue
    _ -> {[], []}
  end

  defp decode({:cert, der, _otp_certificate} = root) do
    [{root, :public_key.pkix_decode_cert(der, :plain)}]
  rescue
    _ -> []
  end
end
