defmodule Lasso.Config.BindAddressRuntimeConfigTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @variables ~w(LASSO_BIND_ADDRESS LASSO_NODE_ID SECRET_KEY_BASE
                LASSO_BLOCK_PUBLICATION_MEMBERS LASSO_BLOCK_PUBLICATION_DATABASE_URL)

  defmodule Ok do
    @moduledoc false
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  setup do
    original = Map.new(@variables, &{&1, System.get_env(&1)})
    Enum.each(@variables, &System.delete_env/1)
    # A distributed test node needs these to read the production settings.
    System.put_env("LASSO_NODE_ID", "bind-address-config-test")
    System.put_env("SECRET_KEY_BASE", String.duplicate("0", 64))

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)
  end

  test "unset or empty, a release listens on every address", %{tmp_dir: dir} do
    assert http(dir)[:ip] == {0, 0, 0, 0}
    System.put_env("LASSO_BIND_ADDRESS", "")
    assert http(dir)[:ip] == {0, 0, 0, 0}
  end

  test "a value that is not an address stops the start, naming the variable and the value",
       %{tmp_dir: dir} do
    for value <- ["localhost", "127.0.0.1:4000", "127.1"] do
      System.put_env("LASSO_BIND_ADDRESS", value)

      assert_raise RuntimeError,
                   "LASSO_BIND_ADDRESS must be an IPv4 or IPv6 address, got: #{inspect(value)}",
                   fn -> http(dir) end
    end
  end

  test "the listener is on the given IPv4 or IPv6 address", %{tmp_dir: dir} do
    for {value, address} <- [
          {"127.0.0.1", {127, 0, 0, 1}},
          {"::1", {0, 0, 0, 0, 0, 0, 0, 1}}
        ] do
      System.put_env("LASSO_BIND_ADDRESS", value)
      assert listening_address(http(dir)) == address
    end
  end

  # The endpoint's adapter hands its `http` options to Plug.Cowboy; this starts a listener
  # from the same options, on a free port.
  defp listening_address(http) do
    ref = make_ref()
    {:ok, _} = Plug.Cowboy.http(Ok, [], Keyword.merge(http, ref: ref, port: 0))
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    {address, _port} = :ranch.get_addr(ref)
    address
  end

  # Read from an empty directory, so a developer's .env file is not loaded.
  defp http(empty_dir) do
    {config, runtime} = {Path.expand("config/config.exs"), Path.expand("config/runtime.exs")}

    merged =
      File.cd!(empty_dir, fn ->
        base = Config.Reader.read!(config, env: :prod)
        Config.Reader.merge(base, Config.Reader.read!(runtime, env: :prod))
      end)

    get_in(merged, [:lasso, LassoWeb.Endpoint, :http])
  end
end
