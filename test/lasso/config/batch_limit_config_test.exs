defmodule Lasso.Config.BatchLimitConfigTest do
  use ExUnit.Case, async: false

  @name "LASSO_MAX_BATCH_REQUESTS"

  setup do
    original = System.get_env(@name)

    on_exit(fn ->
      if original, do: System.put_env(@name, original), else: System.delete_env(@name)
    end)
  end

  test "the batch limit is 100 unless a positive whole number sets it" do
    System.delete_env(@name)
    assert limit() == 100
    System.put_env(@name, "250")
    assert limit() == 250

    for value <- ["", "0", "-5", "50.5", "fifty"] do
      System.put_env(@name, value)
      assert_raise RuntimeError, "#{@name} must be a positive integer", &limit/0
    end
  end

  defp limit do
    "config/runtime.exs"
    |> Path.expand()
    |> Config.Reader.read!(env: :test)
    |> get_in([:lasso, :max_batch_requests])
  end
end
