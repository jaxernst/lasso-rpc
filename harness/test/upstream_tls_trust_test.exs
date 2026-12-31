defmodule Lasso.Harness.UpstreamTlsTrustTest do
  @moduledoc """
  Upstream TLS trusts the operating system's root store, as OTP's `public_key` loads it, and
  nothing else. Each test loads test roots as that store, the way an administrator adds a root
  to the host, and makes real handshakes through an upstream HTTP pool built as Lasso builds it
  or through Lasso's upstream WebSocket client.
  """
  use ExUnit.Case, async: false

  alias Lasso.RPC.Transport.HTTP.Client
  alias Lasso.RPC.Transport.WebSocket.Client, as: WebSocketClient
  alias Lasso.Test.Harness.Unique

  @moduletag :harness
  @moduletag :tmp_dir
  @moduletag feature: ["core-upstream-tls-1"]
  @moduletag timeout: 60_000

  @cert [key: {:namedCurve, :secp256r1}, digest: :sha256]

  defmodule Upstream do
    import Plug.Conn

    def init(observer), do: observer

    def call(conn, observer) do
      send(observer, :upstream)

      if conn.request_path == "/ws",
        do: WebSockAdapter.upgrade(conn, Socket, nil, []),
        else: send_resp(conn, 200, ~s({"jsonrpc":"2.0","id":1,"result":"0x1"}))
    end
  end

  defmodule Socket do
    def init(state), do: {:ok, state}
    def handle_in(_frame, state), do: {:ok, state}
    def handle_info(_message, state), do: {:ok, state}
  end

  defmodule Handler do
    def handle_connect(_connection, state), do: {:ok, state}
    def handle_connect_error(_reason, state), do: {:ok, state}
    def handle_cast(_message, state), do: {:ok, state}
    def handle_info(_message, state), do: {:ok, state}
    def handle_frame(_frame, state), do: {:ok, state}
    def handle_disconnect(_reason, state), do: {:ok, state}
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:public_key, :cacerts_path)
      :public_key.cacerts_clear()
    end)

    finch = :"upstream_tls_#{Unique.integer()}"

    start_supervised!(
      {Finch, name: finch, pools: %{default: Lasso.Application.http_pool_options()}}
    )

    %{finch: finch}
  end

  test "a root in the store is trusted", %{finch: finch, tmp_dir: tmp_dir} do
    root = root("added root")
    trust([root("unrelated root").cert, root.cert], tmp_dir)

    assert {:ok, %{status: 200}} = send_to(serve(leaf(root)), finch)
    assert_received :upstream
  end

  test "a root missing from the store is refused even when the upstream sends it",
       %{finch: finch, tmp_dir: tmp_dir} do
    root = root("unknown root")
    trust([root("trusted root").cert], tmp_dir)

    assert alert(send_to(serve(leaf(root), [root.cert]), finch)) == :unknown_ca
    refute_received :upstream
  end

  test "an expired certificate is refused", %{finch: finch, tmp_dir: tmp_dir} do
    root = root("expiring root")
    trust([root.cert], tmp_dir)
    expired = leaf(root, validity: {{2020, 1, 1}, {2020, 1, 2}})

    assert alert(send_to(serve(expired), finch)) == :certificate_expired
    refute_received :upstream
  end

  test "a certificate for another hostname is refused", %{finch: finch, tmp_dir: tmp_dir} do
    root = root("hostname root")
    trust([root.cert], tmp_dir)

    result = send_to(serve(leaf(root, name: "elsewhere.invalid")), finch)

    # The alert name varies across OTP releases; the hostname check is the contract.
    assert {:error, %Finch.TransportError{reason: {:tls_alert, {_name, message}}}} = result
    assert to_string(message) =~ "hostname_check_failed"
    refute_received :upstream
  end

  # Such a root failed every connect under mint 1.12.0, which decoded the whole store this way.
  test "a root only OTP's lenient decoder reads is trusted", %{finch: finch, tmp_dir: tmp_dir} do
    root = root("lenient root")
    {lenient_root, lenient_leaf} = {utf8_country(root.cert, root), leaf(root)}
    lenient_leaf = Keyword.update!(lenient_leaf, :cert, &utf8_country(&1, root))

    assert_raise MatchError, fn -> :public_key.pkix_decode_cert(lenient_root, :plain) end
    trust([lenient_root], tmp_dir)
    assert [{:cert, ^lenient_root, _otp}] = :public_key.cacerts_get()

    assert {:ok, %{status: 200}} = send_to(serve(lenient_leaf), finch)
    assert_received :upstream
  end

  test "an empty or unreadable store fails every handshake", %{finch: finch, tmp_dir: tmp_dir} do
    root = root("unavailable root")
    port = serve(leaf(root))
    empty = Path.join(tmp_dir, "empty.pem")
    File.write!(empty, "")

    for path <- [empty, Path.join(tmp_dir, "missing.pem")] do
      Application.put_env(:public_key, :cacerts_path, String.to_charlist(path))
      :public_key.cacerts_clear()
      assert_raise ErlangError, fn -> :public_key.cacerts_get() end

      # Mint then verifies against castore's bundle, which does not hold the test root.
      assert alert(send_to(port, finch)) == :unknown_ca
      refute_received :upstream
    end
  end

  test "a WSS upstream from a root in the store is trusted", %{tmp_dir: tmp_dir} do
    root = root("websocket root")
    trust([root("unrelated websocket root").cert, root.cert], tmp_dir)

    assert {:ok, socket} = connect_websocket(serve(leaf(root)))
    assert_received :upstream
    GenServer.stop(socket)
  end

  test "a WSS upstream from a root missing from the store is refused even when it sends the root",
       %{tmp_dir: tmp_dir} do
    root = root("unknown websocket root")
    trust([root("trusted websocket root").cert], tmp_dir)

    assert {:error, {:network_error, %Mint.TransportError{reason: {:tls_alert, {alert, _}}}}} =
             connect_websocket(serve(leaf(root), [root.cert]))

    assert alert == :unknown_ca
    refute_received :upstream
  end

  test "a WSS upstream with a certificate for another hostname is refused", %{tmp_dir: tmp_dir} do
    root = root("websocket hostname root")
    trust([root.cert], tmp_dir)

    assert {:error, {:network_error, %Mint.TransportError{reason: {:tls_alert, {_, message}}}}} =
             connect_websocket(serve(leaf(root, name: "elsewhere.invalid")))

    # The alert name varies across OTP releases; the hostname check is the contract.
    assert to_string(message) =~ "hostname_check_failed"
    refute_received :upstream
  end

  test "a cacerts_path that gives no roots stops Lasso from starting", %{tmp_dir: tmp_dir} do
    empty = Path.join(tmp_dir, "empty.pem")
    File.write!(empty, "")
    directory = Path.join(tmp_dir, "no-pem")
    File.mkdir_p!(directory)

    for {path, reason} <- [
          {empty, ""},
          {Path.join(tmp_dir, "missing.pem"), "loading them failed with enoent"},
          {directory, "no root certificates found"}
        ] do
      boot = """
      Application.load(:lasso)
      endpoint = Application.fetch_env!(:lasso, LassoWeb.Endpoint)
      Application.put_env(:lasso, LassoWeb.Endpoint, Keyword.put(endpoint, :server, false))
      IO.inspect(Application.ensure_all_started(:lasso), label: "boot")
      """

      {output, _status} =
        System.cmd("mix", ["run", "--no-compile", "--no-start", "-e", boot],
          env: [{"ERL_FLAGS", ~s(-public_key cacerts_path '"#{path}"')}],
          stderr_to_stdout: true
        )

      assert output =~ "boot: {:error,"
      assert output =~ "cacerts_path #{path} gives no usable root certificates: #{reason}"
    end
  end

  defp connect_websocket(port) do
    WebSocketClient.start_link("wss://localhost:#{port}/ws", Handler, nil,
      resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
    )
  end

  defp root(name), do: :public_key.pkix_test_root_cert(String.to_charlist(name), @cert)

  defp leaf(root, opts \\ []) do
    name = Keyword.get(opts, :name, "localhost")
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(name)]}
    validity = Keyword.take(opts, [:validity])

    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: root, peer: [{:extensions, [san]} | validity ++ @cert]},
        client_chain: %{root: @cert, peer: @cert}
      })

    Keyword.take(server, [:cert, :key])
  end

  defp trust(roots, tmp_dir) do
    path = Path.join(tmp_dir, "store-#{Unique.integer()}.pem")

    File.write!(
      path,
      :public_key.pem_encode(Enum.map(roots, &{:Certificate, &1, :not_encrypted}))
    )

    :ok = :public_key.cacerts_load(path)
  end

  defp serve(leaf, chain \\ []) do
    ref = {Upstream, make_ref()}

    {:ok, _} =
      Plug.Cowboy.https(
        Upstream,
        self(),
        [ref: ref, ip: {127, 0, 0, 1}, port: 0] ++
          leaf ++ if(chain == [], do: [], else: [cacerts: chain])
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    :ranch.get_port(ref)
  end

  defp send_to(port, finch) do
    body = ~s({"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1})
    url = "https://localhost:#{port}"
    request = Finch.build(:post, url, [{"content-type", "application/json"}], body)
    Client.Finch.bounded_request(request, [finch_name: finch], & &1)
  end

  defp alert({:error, %Finch.TransportError{reason: {:tls_alert, {name, _message}}}}), do: name

  # Re-encodes the certificate's countryName "SE" as a UTF8String, which OTP's `:otp` decoder
  # accepts and its `:plain` decoder rejects, and signs it again with the root's key.
  defp utf8_country(der, root) do
    [tbs, algorithm, _signature] = der |> der_content() |> der_elements()
    country = <<6, 3, 85, 4, 6, 19, 2, "SE">>
    tbs = :binary.replace(tbs, country, <<6, 3, 85, 4, 6, 12, 2, "SE">>, [:global])
    signature = :public_key.sign(tbs, :sha256, root.key)
    der_tlv(0x30, tbs <> algorithm <> der_tlv(0x03, <<0, signature::binary>>))
  end

  defp der_content(der) do
    {_tag, header, length} = der_header(der)
    binary_part(der, header, length)
  end

  defp der_elements(<<>>), do: []

  defp der_elements(content) do
    {_tag, header, length} = der_header(content)
    <<element::binary-size(header + length), rest::binary>> = content
    [element | der_elements(rest)]
  end

  defp der_header(<<tag, 0::1, length::7, _::binary>>), do: {tag, 2, length}

  defp der_header(<<tag, 1::1, bytes::7, rest::binary>>) do
    <<length::size(bytes * 8), _::binary>> = rest
    {tag, 2 + bytes, length}
  end

  defp der_tlv(tag, content) when byte_size(content) < 128,
    do: <<tag, byte_size(content), content::binary>>

  defp der_tlv(tag, content) do
    length = :binary.encode_unsigned(byte_size(content))
    <<tag, 1::1, byte_size(length)::7, length::binary, content::binary>>
  end
end
