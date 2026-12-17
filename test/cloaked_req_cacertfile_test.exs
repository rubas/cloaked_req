defmodule CloakedReq.CACertFileTest do
  use ExUnit.Case, async: true

  alias CloakedReq.AdapterError
  alias CloakedReq.Error
  alias CloakedReq.Pool
  alias CloakedReq.TestServer

  @moduletag :tmp_dir
  @key [key: {:namedCurve, :secp256r1}, digest: :sha256]
  @loopback {127, 0, 0, 1}

  setup %{tmp_dir: dir} do
    root = :public_key.pkix_test_root_cert(~c"test CA", @key)
    path = Path.join(dir, "root.pem")
    File.write!(path, pem(root))
    %{root: root, path: path}
  end

  test "custom roots stay out of the shared cache", %{root: root, path: path} do
    profile = [impersonate: :chrome_136]
    private = [cacertfile: path] ++ profile

    assert_rejected(get(root, [cacertfile: nil] ++ profile))
    assert {:ok, %Req.Response{status: 200}} = get(root, private)
    assert_rejected(get(root, profile))

    other = :public_key.pkix_test_root_cert(~c"second CA", @key)
    assert_rejected(get(other, private))
    File.write!(path, [pem(other), String.replace(pem(root), "\n", "\r\n")])
    assert {:ok, %Req.Response{status: 200}} = get(root, private)
    assert {:ok, %Req.Response{status: 200}} = get(other, private)
  end

  test "each pool reads its own roots once", %{root: root, path: path} do
    other = :public_key.pkix_test_root_cert(~c"second CA", @key)
    first = Pool.new!(cacertfile: path)
    File.write!(path, pem(other))
    second = Pool.new!(cacertfile: path)

    assert {:ok, %Req.Response{status: 200}} = get(root, pool: first)
    assert {:ok, %Req.Response{status: 200}} = get(other, pool: second)
    assert_rejected(get(root, pool: second, insecure_skip_verify: true))
    assert_rejected(get(other, pool: first))
  end

  test "a tunnel still checks the chain and host", %{root: root, path: path} do
    for options <- [[cacertfile: path], [pool: Pool.new!(cacertfile: path)]] do
      assert {:ok, %Req.Response{status: 200}} = get(root, options, :proxy)
      assert_rejected(get(root, options, :wrong_host))
    end

    assert_rejected(get(root, [], :proxy))
  end

  test "a request cannot override a pool or disable verification", %{path: path} do
    assert {:error, %Error{type: :invalid_request}} = Pool.new(cacertfile: path, insecure_skip_verify: true)

    for conflict <- [[pool: Pool.new!()], [insecure_skip_verify: true]] do
      assert {:error, %AdapterError{error: %Error{type: :invalid_request}}} =
               request("https://127.0.0.1:1", [cacertfile: path] ++ conflict)
    end
  end

  test "rejects bad paths without disclosing them", %{tmp_dir: dir, path: path} do
    for invalid <- [false, "", dir, path <> ".missing", path <> <<0>>] do
      assert {:error, %Error{type: :invalid_request} = error} = Pool.new(cacertfile: invalid)
      refute inspect(error) =~ dir
      assert {:error, %AdapterError{error: ^error}} = request("https://127.0.0.1:1", cacertfile: invalid)
    end
  end

  test "rejects an empty bundle with an actionable message", %{path: path} do
    for empty <- ["", " \r\n"] do
      File.write!(path, empty)

      assert {:error, %Error{message: "cacertfile must contain at least one PEM certificate"}} =
               Pool.new(cacertfile: path)
    end
  end

  test "accepts repeated roots and enforces the exact size limit", %{path: path, root: root} do
    bundle = pem(root) <> pem(root)
    File.write!(path, [bundle, :binary.copy(" ", 1_048_576 - byte_size(bundle))])
    assert {:ok, %Pool{}} = Pool.new(cacertfile: path)
    File.write!(path, " ", [:append])
    assert {:error, %Error{type: :invalid_request}} = Pool.new(cacertfile: path)
  end

  test "rejects the whole file if a block is malformed or the file is too large", %{path: path, root: root} do
    valid = pem(root)
    invalid = "-----BEGIN CERTIFICATE-----\nYWJj\n-----END CERTIFICATE-----\n"

    for data <- [
          String.trim_trailing(valid) <> pem(:public_key.pkix_test_root_cert(~c"other CA", @key)),
          valid <> pem(%{cert: <<0x30, 3, 2, 1, 1>>}),
          valid <> "junk",
          pem(%{cert: root.cert <> <<0>>}),
          pem(%{cert: <<0x30, 3, 2, 1, 1>>}) <> valid,
          String.replace(valid, "CERTIFICATE", "TRUSTED CERTIFICATE"),
          String.replace(valid, "-----BEGIN CERTIFICATE-----\n", "-----BEGIN CERTIFICATE-----"),
          valid <> invalid,
          invalid <> valid,
          valid <> "-----BEGIN CERTIFICATE-----",
          valid <> :binary.copy(" ", 1_048_576)
        ] do
      File.write!(path, data)
      assert {:error, %Error{type: :invalid_request}} = Pool.new(cacertfile: path)
    end
  end

  defp pem(root), do: :public_key.pem_encode([{:Certificate, root.cert, :not_encrypted}])

  defp assert_rejected(result) do
    assert {:error, %AdapterError{error: %Error{type: :transport_error, details: details}}} = result
    assert details["debug"] =~ "CERTIFICATE_VERIFY_FAILED"
  end

  defp request(url, options) do
    [url: url, retry: false] |> Req.new() |> CloakedReq.attach(options) |> Req.request()
  end

  # The proxy terminates TLS itself after CONNECT, just like a local inspecting proxy.
  defp get(root, options, mode \\ :direct) do
    ip = if mode == :wrong_host, do: <<127, 0, 0, 2>>, else: <<127, 0, 0, 1>>
    san = {:Extension, {2, 5, 29, 17}, false, [{:iPAddress, ip}]}
    tls = :public_key.pkix_test_data(%{root: root, peer: [extensions: [san]] ++ @key})
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: @loopback, active: false])
    {:ok, port} = :inet.port(listener)
    server = Task.async(fn -> serve(listener, tls, mode) end)

    options =
      if mode == :direct, do: options, else: [connect_options: [proxy: {:http, "127.0.0.1", port, []}]] ++ options

    origin = if mode == :direct, do: port, else: 443
    result = request("https://127.0.0.1:#{origin}/", options)
    Task.await(server)
    :gen_tcp.close(listener)
    result
  end

  defp serve(listener, tls, mode) do
    {:ok, socket} = :gen_tcp.accept(listener, 5000)

    if mode != :direct do
      :ok = :inet.setopts(socket, packet: :http_bin)
      assert {:ok, {:http_request, "CONNECT", _, _}} = :gen_tcp.recv(socket, 0, 5000)
      read_headers(socket)
      :ok = :inet.setopts(socket, packet: :raw)
      :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\n\r\n")
    end

    with {:ok, conn} <- :ssl.handshake(socket, [log_level: :none] ++ tls, 5000),
         {:ok, _request} <- :ssl.recv(conn, 0, 5000) do
      :ok = :ssl.send(conn, TestServer.build_response(200, [], "ok"))
      :ssl.close(conn)
    end
  end

  defp read_headers(socket) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, :http_eoh} -> :ok
      {:ok, {:http_header, _, _, _, _}} -> read_headers(socket)
    end
  end
end
