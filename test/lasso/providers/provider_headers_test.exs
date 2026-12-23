defmodule Lasso.Providers.ProviderHeadersTest do
  use ExUnit.Case, async: true

  alias Lasso.Providers.{HeaderValue, ProviderHeaders}

  test "builds bearer and configured transport headers with explicit auth precedence" do
    headers =
      ProviderHeaders.build(%{
        api_key: "fallback-token",
        headers: %{"x-provider" => "provider-value"},
        auth_headers: [{"Authorization", "Basic explicit"}]
      })
      |> HeaderValue.reveal()
      |> Map.new()

    assert headers["content-type"] == "application/json"
    assert headers["accept"] == "application/json"
    assert headers["x-provider"] == "provider-value"
    assert headers["authorization"] == "Basic explicit"
  end

  test "ignores malformed headers" do
    headers =
      ProviderHeaders.build(%{headers: [{:invalid, nil}, {:valid, "value"}, :invalid]})
      |> HeaderValue.reveal()

    assert {"valid", "value"} in headers
    refute Enum.any?(headers, fn {key, _value} -> key == "invalid" end)
  end

  test "configured values inspect as redacted and reveal unchanged for sending" do
    headers = ProviderHeaders.build(%{api_key: "build-secret", headers: %{"x-key" => "x-secret"}})

    refute inspect(headers) =~ "secret"
    assert {"authorization", "Bearer build-secret"} in HeaderValue.reveal(headers)
    assert {"x-key", "x-secret"} in HeaderValue.reveal(headers)
    assert {"content-type", "application/json"} in headers
  end
end
