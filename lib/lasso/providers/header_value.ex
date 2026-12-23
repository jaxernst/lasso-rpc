defmodule Lasso.Providers.HeaderValue do
  @moduledoc """
  A provider request header value held where provider data is carried.

  It inspects as `[redacted]`, so state, messages and crash reports that hold a fleet
  row, socket row, channel or request template never print the value. A transport
  calls `reveal/1` on a header list only to send it.
  """

  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: String.t()}

  @spec redact([{String.t(), String.t() | t()}]) :: [{String.t(), t()}]
  def redact(headers), do: Enum.map(headers, fn {name, value} -> {name, wrap(value)} end)

  @spec reveal([{term(), term()}]) :: [{term(), term()}]
  def reveal(headers) do
    Enum.map(headers, fn
      {name, %__MODULE__{value: value}} -> {name, value}
      header -> header
    end)
  end

  defp wrap(%__MODULE__{} = value), do: value
  defp wrap(value), do: %__MODULE__{value: value}

  defimpl Inspect do
    def inspect(_value, _opts), do: "[redacted]"
  end
end
