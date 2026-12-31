defmodule Lasso.Config.CorsRuntimeConfigTest do
  use ExUnit.Case, async: false

  setup do
    original = System.get_env("LASSO_CORS_ORIGINS")
    System.delete_env("LASSO_CORS_ORIGINS")

    on_exit(fn ->
      if original,
        do: System.put_env("LASSO_CORS_ORIGINS", original),
        else: System.delete_env("LASSO_CORS_ORIGINS")
    end)
  end

  test "unset, blank or *, no list is configured" do
    assert cors_origins() == nil

    for value <- ["", "  ", "*", "https://app.example.com,*"] do
      assert cors_origins(value) == nil, value
    end
  end

  test "origins are read with their scheme, host and port" do
    assert cors_origins("https://App.example.com, http://localhost:3000,https://*.example.org") ==
             [
               {"https", "app.example.com", 443},
               {"http", "localhost", 3000},
               {"https", "*.example.org", 443}
             ]
  end

  test "an entry that isn't an origin fails startup" do
    for entry <- [
          "app.example.com",
          "https://",
          "https://app.example.com/",
          "https://app.example.com?a=1",
          "https://user@app.example.com",
          "https://app.example.com:0",
          "https://app.example.com:65536",
          "https://app.*.com",
          "https://*",
          "https://*example.com",
          "https://app.example.com,,https://b.example.com"
        ] do
      assert_raise RuntimeError, ~r/LASSO_CORS_ORIGINS entry/, fn -> cors_origins(entry) end
    end
  end

  defp cors_origins(value) do
    System.put_env("LASSO_CORS_ORIGINS", value)
    cors_origins()
  end

  defp cors_origins do
    runtime = Config.Reader.read!(Path.expand("config/runtime.exs"), env: :test)
    runtime[:lasso][:cors_origins]
  end
end
