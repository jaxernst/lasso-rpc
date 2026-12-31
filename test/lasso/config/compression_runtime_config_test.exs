defmodule Lasso.Config.CompressionRuntimeConfigTest do
  use ExUnit.Case, async: false

  @variables ~w(LASSO_HTTP_COMPRESSION PORT)

  setup do
    original = Map.new(@variables, &{&1, System.get_env(&1)})
    Enum.each(@variables, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    System.put_env("PORT", "4123")
  end

  test "compression is off unless it is turned on, and keeps the port" do
    assert http() == [port: 4123]

    for {value, compress} <- [{"true", true}, {"1", true}, {"false", nil}, {"0", nil}] do
      System.put_env("LASSO_HTTP_COMPRESSION", value)
      assert http()[:compress] == compress, value
      assert http()[:port] == 4123, value
    end
  end

  test "any other value fails startup" do
    System.put_env("LASSO_HTTP_COMPRESSION", "yes")
    assert_raise RuntimeError, ~r/LASSO_HTTP_COMPRESSION must be/, fn -> http() end
  end

  defp http do
    runtime = Config.Reader.read!(Path.expand("config/runtime.exs"), env: :test)
    runtime[:lasso][LassoWeb.Endpoint][:http]
  end
end
