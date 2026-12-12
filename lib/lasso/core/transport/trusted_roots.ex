defmodule Lasso.Core.Transport.TrustedRoots do
  @moduledoc """
  TLS options that trust the operating system's root certificates.

  Mint decodes every configured root with `:public_key.pkix_decode_cert/2` when it
  builds its chain check, so one root it cannot decode fails every TLS connect.
  Some operating system stores carry such a root, for example one installed by
  device management. Lasso passes only the roots that decode, read once per node.
  When the operating system store is unavailable or none of its roots decode, no
  option is set and Mint falls back to its own default.
  """

  @spec transport_opts() :: keyword()
  def transport_opts do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        opts = load()
        :persistent_term.put(__MODULE__, opts)
        opts

      opts ->
        opts
    end
  end

  defp load do
    case Enum.flat_map(:public_key.cacerts_get(), &decodable/1) do
      [] -> []
      cacerts -> [cacerts: cacerts]
    end
  rescue
    _ -> []
  end

  defp decodable({:cert, der, _otp_certificate}) do
    _ = :public_key.pkix_decode_cert(der, :plain)
    [der]
  rescue
    _ -> []
  end
end
