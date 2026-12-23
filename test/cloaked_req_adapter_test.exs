defmodule CloakedReq.AdapterTest do
  @moduledoc """
  Verifies Req adapter integration, option wiring, and non-network validation behavior.
  """

  use ExUnit.Case, async: true

  alias CloakedReq.AdapterError
  alias CloakedReq.Error
  alias CloakedReq.Request
  alias CloakedReq.Response

  doctest AdapterError, import: false

  # -------------------------------------------------------------------
  # Req bridge: to_native_payload/1
  # -------------------------------------------------------------------

  test "req bridge maps Req request into native payload" do
    request =
      [url: "https://example.com", method: :post, headers: [{"x-demo", "1"}], body: "payload"]
      |> Req.new()
      |> CloakedReq.attach(impersonate: :chrome_136, insecure_skip_verify: true)

    assert {:ok, {payload, body}} = Request.to_native_payload(request)
    assert payload[:method] == "POST"
    assert payload[:url] == "https://example.com"
    assert body == "payload"
    assert payload[:emulation] == "chrome_136"
    assert payload[:insecure_skip_verify]
    assert {"x-demo", "1"} in payload[:headers]
  end

  test "req bridge maps supported connect_options into native payload" do
    request =
      [
        url: "https://example.com",
        connect_options: [
          timeout: 1_000,
          proxy: {:http, "127.0.0.1", 8888, []},
          proxy_headers: [{"proxy-authorization", "Basic token"}]
        ]
      ]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:connect_timeout_ms] == 1_000

    assert payload[:proxy] == %{
             url: "http://127.0.0.1:8888",
             headers: [{"proxy-authorization", "Basic token"}]
           }
  end

  test "request timeouts and the body limit must fit the native unsigned 64-bit fields" do
    max = Integer.pow(2, 64) - 1
    request = Req.new(url: "https://example.com")

    valid = CloakedReq.attach(request, receive_timeout: max, connect_options: [timeout: max], max_body_size: max)

    assert {:ok, {%{receive_timeout_ms: ^max, connect_timeout_ms: ^max, max_body_size_bytes: ^max}, nil}} =
             Request.to_native_payload(valid)

    for {field, options} <- [
          {"receive_timeout", [receive_timeout: max + 1]},
          {"connect_options timeout", [connect_options: [timeout: max + 1]]},
          {"max_body_size", [max_body_size: max + 1]}
        ] do
      invalid = CloakedReq.attach(request, options)
      assert {:error, %Error{type: :invalid_request, message: message}} = Request.to_native_payload(invalid)
      assert message == "#{field} must be at most #{max}"
    end
  end

  test "adapter returns adapter error on an unsupported into" do
    for into <- [:other, fn _data -> :ok end, 1] do
      request = [url: "https://example.com", into: into] |> Req.new() |> CloakedReq.attach()

      assert {^request, %AdapterError{} = exception} = CloakedReq.run(request)
      assert exception.message == "invalid_request: into must be a 2-arity function, a collectable or :self"
      assert %Error{type: :invalid_request} = exception.error
    end
  end

  # -------------------------------------------------------------------
  # URL validation
  # -------------------------------------------------------------------

  test "relative URL (missing scheme/host) returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    request = %{request | url: URI.parse("/relative/path")}

    assert {:error, %Error{type: :invalid_request, message: "url must be an absolute http(s) URL"}} =
             Request.to_native_payload(request)
  end

  test "relative URL path returns error" do
    request =
      [url: %URI{scheme: "https", host: "example.com", path: "items"}]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "url path must start with a slash"}} =
             Request.to_native_payload(request)
  end

  test "unsupported scheme returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    request = %{request | url: URI.parse("ftp://example.com/file")}

    assert {:error, %Error{type: :invalid_request, message: "url must be an absolute http(s) URL"}} =
             Request.to_native_payload(request)
  end

  # -------------------------------------------------------------------
  # Impersonate option validation
  # -------------------------------------------------------------------

  test "non-atom impersonate value returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(impersonate: "chrome_136")

    assert {:error, %Error{type: :invalid_request, message: "impersonate must be a profile atom"}} =
             Request.to_native_payload(request)
  end

  # -------------------------------------------------------------------
  # Timeout validation
  # -------------------------------------------------------------------

  test "infinity receive_timeout returns error" do
    request =
      [url: "https://example.com", receive_timeout: :infinity]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "receive_timeout must be a positive integer"}} =
             Request.to_native_payload(request)
  end

  test "zero receive_timeout returns error" do
    request =
      [url: "https://example.com", receive_timeout: 0]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "receive_timeout must be a positive integer"}} =
             Request.to_native_payload(request)
  end

  test "negative receive_timeout returns error" do
    request =
      [url: "https://example.com", receive_timeout: -1]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "receive_timeout must be a positive integer"}} =
             Request.to_native_payload(request)
  end

  test "string receive_timeout returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    request = Req.Request.put_option(request, :receive_timeout, "5000")

    assert {:error, %Error{type: :invalid_request, message: "receive_timeout must be a positive integer"}} =
             Request.to_native_payload(request)
  end

  test "unsupported connect_options return error" do
    request =
      [url: "https://example.com", connect_options: [protocols: [:http2]]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error,
            %Error{
              type: :invalid_request,
              message: "unsupported connect_options for CloakedReq adapter: :protocols"
            }} = Request.to_native_payload(request)
  end

  test "non-keyword connect_options return error" do
    request =
      [url: "https://example.com", connect_options: [:bad]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "connect_options must be a keyword list"}} =
             Request.to_native_payload(request)
  end

  test "invalid connect_options timeout returns error" do
    request =
      [url: "https://example.com", connect_options: [timeout: :infinity]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "connect_options timeout must be a positive integer"}} =
             Request.to_native_payload(request)
  end

  test "IPv6 proxy host is bracketed in the proxy URL" do
    request =
      [url: "https://example.com", connect_options: [proxy: {:http, "::1", 8080, []}]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:proxy] == %{url: "http://[::1]:8080", headers: []}
  end

  test "bracketed IPv6 proxy host is kept as is in the proxy URL" do
    request =
      [url: "https://example.com", connect_options: [proxy: {:http, "[::1]", 8080, []}]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:proxy] == %{url: "http://[::1]:8080", headers: []}
  end

  test "proxy_headers without proxy returns error" do
    request =
      [url: "https://example.com", connect_options: [proxy_headers: [{"proxy-authorization", "Basic token"}]]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "connect_options proxy_headers require proxy"}} =
             Request.to_native_payload(request)
  end

  test "proxy_headers map returns error" do
    request =
      [
        url: "https://example.com",
        connect_options: [
          proxy: {:http, "127.0.0.1", 8888, []},
          proxy_headers: %{"proxy-authorization" => "Basic token"}
        ]
      ]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error, %Error{type: :invalid_request, message: "connect_options proxy_headers must be a list"}} =
             Request.to_native_payload(request)
  end

  test "proxy_headers with a non-binary value returns error" do
    request =
      [
        url: "https://example.com",
        connect_options: [proxy: {:http, "127.0.0.1", 8888, []}, proxy_headers: [{"proxy-authorization", :token}]]
      ]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error,
            %Error{type: :invalid_request, message: "connect_options proxy_headers must be binary header pairs"}} =
             Request.to_native_payload(request)
  end

  test "proxy options return error" do
    request =
      [url: "https://example.com", connect_options: [proxy: {:http, "127.0.0.1", 8888, timeout: 100}]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:error,
            %Error{
              type: :invalid_request,
              message: "connect_options proxy options are not supported by CloakedReq adapter"
            }} = Request.to_native_payload(request)
  end

  # -------------------------------------------------------------------
  # insecure_skip_verify validation
  # -------------------------------------------------------------------

  test "non-boolean insecure_skip_verify returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(insecure_skip_verify: "yes")

    assert {:error, %Error{type: :invalid_request, message: "insecure_skip_verify must be a boolean"}} =
             Request.to_native_payload(request)
  end

  # -------------------------------------------------------------------
  # Body encoding
  # -------------------------------------------------------------------

  test "iodata body (list of binaries) is accepted" do
    request =
      [url: "https://example.com", method: :post, body: ["hello", " ", "world"]]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {_payload, body}} = Request.to_native_payload(request)
    assert body == "hello world"
  end

  test "non-iodata body (integer) returns error" do
    request =
      [url: "https://example.com", method: :post]
      |> Req.new()
      |> CloakedReq.attach()

    request = %{request | body: 42}

    assert {:error, %Error{type: :invalid_request, message: "request body must be binary or iodata"}} =
             Request.to_native_payload(request)
  end

  test "nil body produces nil body element" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {_payload, body}} = Request.to_native_payload(request)
    assert body == nil
  end

  # -------------------------------------------------------------------
  # max_body_size option validation
  # -------------------------------------------------------------------

  test "non-integer max_body_size returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: "big")

    assert {:error, %Error{type: :invalid_request, message: "max_body_size must be a positive integer or :unlimited"}} =
             Request.to_native_payload(request)
  end

  test "zero max_body_size returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: 0)

    assert {:error, %Error{type: :invalid_request, message: "max_body_size must be a positive integer or :unlimited"}} =
             Request.to_native_payload(request)
  end

  test "negative max_body_size returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: -1)

    assert {:error, %Error{type: :invalid_request, message: "max_body_size must be a positive integer or :unlimited"}} =
             Request.to_native_payload(request)
  end

  test "unlimited max_body_size produces nil in payload" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: :unlimited)

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:max_body_size_bytes] == nil
  end

  test "request body exceeding max_body_size returns error" do
    request =
      [url: "https://example.com", method: :post, body: String.duplicate("x", 1000)]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: 500)

    assert {:error, %Error{type: :invalid_request, message: "request body exceeds max_body_size"} = error} =
             Request.to_native_payload(request)

    assert error.details == %{"size" => 1000, "limit" => 500}
  end

  test "request body within max_body_size passes" do
    request =
      [url: "https://example.com", method: :post, body: "small"]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: 1000)

    assert {:ok, {_payload, body}} = Request.to_native_payload(request)
    assert body == "small"
  end

  test "iodata body exceeding max_body_size returns error" do
    request =
      [url: "https://example.com", method: :post, body: [String.duplicate("a", 600), String.duplicate("b", 600)]]
      |> Req.new()
      |> CloakedReq.attach(max_body_size: 1000)

    assert {:error, %Error{type: :invalid_request, message: "request body exceeds max_body_size"} = error} =
             Request.to_native_payload(request)

    assert error.details == %{"size" => 1200, "limit" => 1000}
  end

  test "default max_body_size is 10 MB in payload" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:max_body_size_bytes] == 10_485_760
  end

  # -------------------------------------------------------------------
  # local_address option validation
  # -------------------------------------------------------------------

  test "IPv4 tuple is normalized to string" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: {192, 168, 1, 1})

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:local_address] == "192.168.1.1"
  end

  test "IPv6 tuple is normalized to string" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: {0, 0, 0, 0, 0, 0, 0, 1})

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:local_address] == "::1"
  end

  test "local_address string is sent in canonical form" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: "127.1")

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:local_address] == "127.0.0.1"
  end

  test "nil local_address produces nil in payload" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach()

    assert {:ok, {payload, _body}} = Request.to_native_payload(request)
    assert payload[:local_address] == nil
  end

  test "invalid local_address string returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: "not-an-ip")

    assert {:error, %Error{type: :invalid_request, message: "local_address is not a valid IP address"}} =
             Request.to_native_payload(request)
  end

  test "packed binary local_address returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: <<192, 168, 1, 1>>)

    assert {:error, %Error{type: :invalid_request, message: "local_address is not a valid IP address"}} =
             Request.to_native_payload(request)
  end

  test "local_address with an IPv6 scope returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: "fe80::1%eth0")

    assert {:error, %Error{type: :invalid_request, message: "local_address is not a valid IP address"}} =
             Request.to_native_payload(request)
  end

  test "invalid local_address tuple returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: {999, 0, 0, 1})

    assert {:error, %Error{type: :invalid_request}} = Request.to_native_payload(request)
  end

  test "non-tuple/non-string local_address returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(local_address: 12_345)

    assert {:error, %Error{type: :invalid_request, message: "local_address must be an IP address string or tuple"}} =
             Request.to_native_payload(request)
  end

  # -------------------------------------------------------------------
  # Cookie jar option validation
  # -------------------------------------------------------------------

  test "non-CookieJar cookie_jar value returns error" do
    request =
      [url: "https://example.com"]
      |> Req.new()
      |> CloakedReq.attach(cookie_jar: %{ref: make_ref()})

    assert {^request, %AdapterError{} = exception} = CloakedReq.run(request)
    assert exception.message == "invalid_request: cookie_jar must be a %CloakedReq.CookieJar{}"
  end

  # -------------------------------------------------------------------
  # Response decoding: from_native/2
  # -------------------------------------------------------------------

  test "from_native/2 builds a Req response from status, headers, and body" do
    meta = %{
      status: 200,
      headers: [{"content-type", "text/plain"}]
    }

    assert %Req.Response{} = response = Response.from_native(meta, "ok")
    assert response.status == 200
    assert response.body == "ok"
    assert response.headers["content-type"] == ["text/plain"]
  end
end
