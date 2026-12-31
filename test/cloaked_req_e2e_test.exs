defmodule CloakedReq.E2ETest do
  @moduledoc """
  End-to-end tests exercising the full Elixir -> NIF -> Rust wreq -> TCP pipeline.
  """

  use ExUnit.Case, async: true

  alias CloakedReq.AdapterError
  alias CloakedReq.Error
  alias CloakedReq.TestServer

  test "GET returns 200 with body and response headers" do
    response = TestServer.build_response(200, [{"content-type", "text/plain"}, {"x-server", "test"}], "hello")
    {url, server} = TestServer.start(response: response)

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200
    assert resp.body == "hello"
    assert "test" in resp.headers["x-server"]

    raw = TestServer.get_request(server)
    assert raw =~ ~r/^GET \/ HTTP\/1\.1/
  end

  test "a string method reaches the server" do
    {url, server} = TestServer.start(response: TestServer.build_response(207, [], "ok"))

    req = [url: url, method: "PROPFIND", retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{status: 207}} = Req.request(req)
    assert TestServer.get_request(server) =~ ~r/^PROPFIND \/ HTTP\/1\.1/
  end

  test "POST sends body and receives 201" do
    response = TestServer.build_response(201, [{"content-type", "text/plain"}], "created")
    {url, server} = TestServer.start(response: response)

    req = [url: url, method: :post, body: "hello world", retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 201
    assert resp.body == "created"

    raw = TestServer.get_request(server)
    assert raw =~ ~r/^POST \/ HTTP\/1\.1/
    assert raw =~ "hello world"
  end

  test "POST transmits a large refcounted body intact" do
    # A body over 64 bytes is a refcounted BEAM binary, so the NIF saves it by
    # reference and copies the bytes on the Tokio thread. Verify those bytes
    # reach the server unchanged.
    body = String.duplicate("cloaked-req-payload-", 6_000)
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], "ok")
    {url, server} = TestServer.start(response: response)

    req = [url: url, method: :post, body: body, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{status: 200}} = Req.request(req)

    raw = TestServer.get_request(server)
    [_headers, received_body] = :binary.split(raw, "\r\n\r\n")
    assert received_body == body
  end

  test "custom request headers reach the server" do
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], "ok")
    {url, server} = TestServer.start(response: response)

    req =
      [url: url, headers: [{"x-trace-id", "abc-123"}, {"x-source", "elixir-test"}], retry: false]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, _resp} = Req.request(req)

    raw = TestServer.get_request(server)
    assert raw =~ ~r/x-trace-id:\s*abc-123/i
    assert raw =~ ~r/x-source:\s*elixir-test/i
  end

  test "a Latin-1 response header value arrives as the raw bytes" do
    disposition = <<"attachment; filename=\"M", 0xE4, "rz.pdf\"">>
    response = TestServer.build_response(200, [{"content-disposition", disposition}], "ok")
    {url, _server} = TestServer.start(response: response)

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.headers["content-disposition"] == [disposition]
  end

  test "404 status is propagated with body" do
    response = TestServer.build_response(404, [{"content-type", "text/plain"}], "not found")
    {url, _server} = TestServer.start(response: response)

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 404
    assert resp.body == "not found"
  end

  test "response body at exact max_body_size succeeds" do
    body = String.duplicate("x", 512)
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], body)
    {url, _server} = TestServer.start(response: response)

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach(max_body_size: 512)

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200
    assert byte_size(resp.body) == 512
  end

  test "response exceeding max_body_size returns adapter error" do
    body = String.duplicate("x", 600)
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], body)
    {url, _server} = TestServer.start(response: response)

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach(max_body_size: 500)

    assert {:error, %AdapterError{} = error} = Req.request(req)
    assert error.error.type == :invalid_request
    assert error.error.message == "response body exceeds max_body_size"
  end

  describe "gzip response body" do
    test "decodes every member and ignores the bytes after the last one" do
      for tail <- ["", "\n", <<0, 0, 0>>] do
        {:ok, resp} = request_gzip(:zlib.gzip("first;") <> :zlib.gzip("second;") <> tail)

        assert resp.body == "first;second;"
        assert Req.Response.get_header(resp, "content-encoding") == []
        assert Req.Response.get_header(resp, "content-length") == []
      end
    end

    test "decodes members that arrive in separate reads" do
      parts = for _ <- 1..3, do: :crypto.strong_rand_bytes(200_000)

      {:ok, resp} = parts |> Enum.map_join(&:zlib.gzip/1) |> request_gzip()
      assert resp.body == IO.iodata_to_binary(parts)
    end

    test "max_body_size counts the decompressed bytes of all members" do
      member = "x" |> String.duplicate(300) |> :zlib.gzip()
      body = member <> member

      assert {:ok, %Req.Response{}} = request_gzip(body, max_body_size: 600)
      assert {:error, %AdapterError{error: error}} = request_gzip(body, max_body_size: 599)
      assert error.message == "response body exceeds max_body_size"
    end

    test "a body cut off in a member returns Req.TransportError :closed" do
      body = :zlib.gzip("first;") <> binary_part(:zlib.gzip("second;"), 0, 15)
      assert {:error, %Req.TransportError{reason: :closed}} = request_gzip(body)
    end

    test "an empty body stays empty" do
      assert {:ok, %Req.Response{body: ""}} = request_gzip("")
    end
  end

  test "server delay past receive_timeout returns Req.TransportError :timeout" do
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], "late")
    {url, _server} = TestServer.start(response: response, delay_ms: 500)

    req = [url: url, receive_timeout: 100, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:error, %Req.TransportError{reason: :timeout}} = Req.request(req)
  end

  test "a refused connection returns Req.TransportError :econnrefused and Req retries it" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)
    test_pid = self()

    req =
      [url: "http://127.0.0.1:#{port}/", max_retries: 2, retry_delay: 0, retry_log_level: false]
      |> Req.new()
      |> CloakedReq.attach()
      |> Req.Request.append_request_steps(count_attempt: &tap(&1, fn _ -> send(test_pid, :attempt) end))

    assert {:error, %Req.TransportError{reason: :econnrefused}} = Req.request(req)
    assert_received :attempt
    assert_received :attempt
    assert_received :attempt
    refute_received :attempt
  end

  test "a server that closes without a response returns Req.TransportError :closed" do
    {url, _server} = TestServer.start(response: "")

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:error, %Req.TransportError{reason: :closed}} = Req.request(req)
  end

  test "a malformed response returns CloakedReq.AdapterError and Req does not retry it" do
    {url, _server} = TestServer.start(response: "NOT-HTTP\r\n\r\n")
    test_pid = self()

    req =
      [url: url, max_retries: 2, retry_delay: 0, retry_log_level: false]
      |> Req.new()
      |> CloakedReq.attach()
      |> Req.Request.append_request_steps(count_attempt: &tap(&1, fn _ -> send(test_pid, :attempt) end))

    assert {:error, %AdapterError{error: %Error{type: :transport_error}}} = Req.request(req)
    assert_received :attempt
    refute_received :attempt
  end

  test "Req connect_options proxy and proxy_headers are used" do
    proxy_response = TestServer.build_response(200, [{"content-type", "text/plain"}], "proxied")
    {proxy_url, proxy_server} = TestServer.start(response: proxy_response)
    proxy_uri = URI.parse(proxy_url)

    req =
      [
        url: "http://example.invalid/proxied",
        retry: false,
        connect_options: [
          proxy: {:http, proxy_uri.host, proxy_uri.port, []},
          proxy_headers: [{"proxy-authorization", "Basic token"}]
        ]
      ]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200
    assert resp.body == "proxied"

    raw = TestServer.get_request(proxy_server)
    assert raw =~ ~r/^GET http:\/\/example\.invalid\/proxied HTTP\/1\.1/
    assert raw =~ ~r/proxy-authorization:\s*Basic token/i
  end

  test "binary non-UTF8 body is preserved through round-trip" do
    binary_body = <<0xFF, 0xFE, 0x00, 0x01, 0x80, 0xC0>> <> :crypto.strong_rand_bytes(122)
    response = TestServer.build_response(200, [{"content-type", "application/octet-stream"}], binary_body)
    {url, _server} = TestServer.start(response: response)

    req = [url: url, retry: false, decode_body: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200
    assert resp.body == binary_body
  end

  test "redirect from server A to server B returns final response" do
    # Server B (destination) returns 200
    final_response = TestServer.build_response(200, [{"content-type", "text/plain"}], "arrived")
    {dest_url, _dest_server} = TestServer.start(response: final_response)

    # Server A returns 302 redirect to server B
    redirect_response = TestServer.build_response(302, [{"location", dest_url}], "")
    {origin_url, _origin_server} = TestServer.start(response: redirect_response)

    req = [url: origin_url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200
    assert resp.body == "arrived"
  end

  # wreq reads each of these as 127.0.0.1, and URI reads another host.
  for {name, host} <- [
        {"fullwidth digits", "１２７.0.0.1"},
        {"ideographic full stops", "127。0。0。1"},
        {"a percent-encoded digit", "%3127.0.0.1"},
        {"a soft hyphen", "1\u00AD27.0.0.1"}
      ] do
    test "a host with #{name} never reaches the server that wreq reads from it" do
      {url, server} = TestServer.start(response: TestServer.build_response(200, [], "ok"))
      url = String.replace(url, "127.0.0.1", unquote(host))

      req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

      assert {:error, %AdapterError{error: %Error{type: :invalid_request} = error}} = Req.request(req)
      assert error.details == %{"url_host" => URI.parse(url).host, "client_host" => "127.0.0.1"}

      refute_received {:test_server_request, ^server, _request}
      Process.unlink(server)
      Process.exit(server, :kill)
    end
  end

  test "a backslash does not end the host" do
    # Nothing listens on port 9 of 127.0.0.1.
    req = [url: "http://127.0.0.1\\.shop.example:9/x", retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:error, %AdapterError{error: %Error{type: :invalid_request} = error}} = Req.request(req)
    assert error.details == %{"url_host" => "127.0.0.1\\.shop.example", "client_host" => "127.0.0.1"}
  end

  test "an international host goes out in Punycode" do
    for url <- ["http://Bücher.invalid/", URI.encode("http://bücher.invalid/")] do
      {proxy_url, proxy_server} = TestServer.start(response: TestServer.build_response(200, [], "ok"))
      proxy = URI.parse(proxy_url)

      req =
        [url: url, retry: false, connect_options: [proxy: {:http, proxy.host, proxy.port, []}]]
        |> Req.new()
        |> CloakedReq.attach()

      assert {:ok, %Req.Response{status: 200}} = Req.request(req)
      assert TestServer.get_request(proxy_server) =~ ~r/^GET http:\/\/xn--bcher-kva\.invalid\/ HTTP\/1\.1/
    end
  end

  test "upper-case hosts and paths with a space reach the server" do
    {url, server} = TestServer.start(response: TestServer.build_response(200, [], "ok"))
    url = String.replace(url, "127.0.0.1", "LOCALHOST") <> "a b"

    req = [url: url, retry: false] |> Req.new() |> CloakedReq.attach()

    assert {:ok, %Req.Response{status: 200}} = Req.request(req)
    assert TestServer.get_request(server) =~ ~r/^GET \/a%20b HTTP\/1\.1/
  end

  test "local_address option binds to specified source IP" do
    response = TestServer.build_response(200, [{"content-type", "text/plain"}], "bound")
    {url, server} = TestServer.start(response: response)

    # The kernel picks 127.0.0.1 as the default source, so bind a different loopback address.
    req =
      [url: url, retry: false]
      |> Req.new()
      |> CloakedReq.attach(local_address: {127, 0, 0, 2})

    assert {:ok, %Req.Response{} = resp} = Req.request(req)
    assert resp.status == 200

    assert TestServer.get_peer_address(server) == {127, 0, 0, 2}
  end

  defp request_gzip(body, options \\ []) do
    response = TestServer.build_response(200, [{"content-encoding", "gzip"}], body)
    {url, _server} = TestServer.start(response: response)

    [url: url, retry: false] |> Req.new() |> CloakedReq.attach(options) |> Req.request()
  end
end
