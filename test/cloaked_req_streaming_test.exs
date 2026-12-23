defmodule CloakedReq.StreamingTest do
  @moduledoc """
  Verifies Req's `:into` option through the full Elixir -> NIF -> Rust wreq -> TCP pipeline.
  """

  use ExUnit.Case, async: true

  alias CloakedReq.AdapterError
  alias CloakedReq.CollectorRecorder
  alias CloakedReq.CookieJar
  alias CloakedReq.Error
  alias CloakedReq.Pool
  alias CloakedReq.TestServer
  alias Req.Response.Async

  @chunk String.duplicate("x", 65_536)

  describe "into: fun" do
    test "gets each chunk with the request and the response so far" do
      url = serve_chunks(["one", "two", "three"])

      fun = fn {:data, data}, {req, resp} ->
        assert resp.status == 200
        assert resp.headers["x-kind"] == ["stream"]
        assert resp.body == ""

        {:cont,
         {Req.Request.put_private(req, :last, data), Req.Response.update_private(resp, :all, data, &(&1 <> data))}}
      end

      assert {req, %Req.Response{status: 200, body: ""} = resp} = url |> new() |> Req.run(into: fun)
      assert resp.private.all == "onetwothree"
      assert String.ends_with?("onetwothree", req.private.last)
      refute_stream_message()
    end

    test "a halt returns the response, stops the download and closes the connection" do
      req = new(serve_endless())
      halt = fn {:data, _data}, {req, resp} -> {:halt, {req, %{resp | body: "halted"}}} end

      assert {:ok, %Req.Response{status: 200, body: "halted"}} =
               run_without_gc(fn -> tap(Req.request(req, into: halt), fn _ -> refute_stream_message() end) end)

      assert_receive {:closed, _sent}, 5_000
    end

    test "an exception in the function reaches the caller and closes the connection" do
      req = new(serve_endless())

      assert run_without_gc(fn ->
               assert_raise RuntimeError, "boom", fn -> Req.request(req, into: fn _data, _acc -> raise "boom" end) end
               refute_stream_message()
             end) == :ok

      assert_receive {:closed, _sent}, 5_000
    end

    test "any other return value raises like with Finch" do
      message = "expected {:cont, acc} or {:halt, acc}, got: :ok"

      assert_raise ArgumentError, message, fn ->
        serve_endless() |> new() |> Req.request(into: fn _data, _acc -> :ok end)
      end
    end

    test "a connection that closes in the body returns Req.TransportError :closed" do
      url = serve_broken("partial")
      test_pid = self()

      fun = fn {:data, data}, acc ->
        send(test_pid, {:got, data})
        {:cont, acc}
      end

      assert {:error, %Req.TransportError{reason: :closed}} = url |> new() |> Req.request(into: fun)
      assert_received {:got, "partial"}
      refute_stream_message()
    end

    test "a refused connection returns Req.TransportError :econnrefused" do
      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listen)
      :ok = :gen_tcp.close(listen)

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               "http://127.0.0.1:#{port}/" |> new() |> Req.request(into: fn _data, acc -> {:cont, acc} end)
    end
  end

  describe "into: collectable" do
    test "collects a body with status 200" do
      assert {:ok, %Req.Response{body: body}} = ["one", "two"] |> serve_chunks() |> new() |> Req.request(into: [])
      assert IO.iodata_to_binary(body) == "onetwo"
    end

    @tag :tmp_dir
    test "writes to a file stream", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "body")

      assert {:ok, %Req.Response{body: %File.Stream{}}} =
               ["one", "two"] |> serve_chunks() |> new() |> Req.request(into: File.stream!(path))

      assert File.read!(path) == "onetwo"
    end

    test "leaves the collectable alone for any other status and decodes that body as usual" do
      url = serve_chunks([~s({"error":), ~s("gone"})], status: 404, headers: ["content-type: application/json\r\n"])

      assert {:ok, %Req.Response{status: 404, body: %{"error" => "gone"}}} =
               url |> new() |> Req.request(into: recorder())

      refute_received {:collector, _command}
    end

    test "halts the collector when the connection closes in the body" do
      assert {:error, %Req.TransportError{reason: :closed}} =
               "partial" |> serve_broken() |> new() |> Req.request(into: recorder())

      assert_received {:collector, {:cont, "partial"}}
      assert_received {:collector, :halt}
      refute_received {:collector, :done}
    end

    test "halts a collector that raises" do
      req = ["one", "two"] |> serve_chunks() |> new()
      collectable = %{recorder() | raise?: true}

      assert_raise RuntimeError, "collector failed", fn -> Req.request(req, into: collectable) end
      assert_received {:collector, {:cont, _data}}
      assert_received {:collector, :halt}
      refute_received {:collector, _command}
      refute_stream_message()
    end
  end

  describe "into: :self" do
    test "delivers the body as messages for Req.parse_message/2" do
      resp = ["one", "two"] |> serve_chunks() |> new() |> Req.request!(into: :self)

      assert %Req.Response{status: 200, body: %Async{}} = resp
      assert Req.parse_message(resp, {make_ref(), :done}) == :unknown
      assert Req.parse_message(resp, :other) == :unknown
      assert receive_body(resp) == "onetwo"
      refute_stream_message()
    end

    test "is enumerable" do
      resp = ["one", "two"] |> serve_chunks() |> new() |> Req.request!(into: :self)
      assert Enum.join(resp.body) == "onetwo"
      refute_stream_message()
    end

    test "an enumeration that stops early closes the connection" do
      resp = serve_endless() |> new() |> Req.request!(into: :self)
      assert [<<_first, _rest::binary>>] = Enum.take(resp.body, 1)
      assert_receive {:closed, _sent}, 5_000
      refute_stream_message()
    end

    test "Req.cancel_async_response/1 closes the connection and clears the mailbox" do
      resp = serve_endless() |> new() |> Req.request!(into: :self)
      ref = resp.body.ref
      wait_for_message(ref)

      assert Req.cancel_async_response(resp) == :ok
      assert_receive {:closed, _sent}, 5_000
      refute_stream_message()
      assert Req.cancel_async_response(resp) == :ok
    end

    test "a connection that closes in the body ends with an error" do
      resp = "partial" |> serve_broken() |> new() |> Req.request!(into: :self)
      assert {:ok, [data: "partial"]} = next_message(resp)
      assert {:error, %Req.TransportError{reason: :closed}} = next_message(resp)
      refute_stream_message()

      resp = "partial" |> serve_broken() |> new() |> Req.request!(into: :self)
      assert_raise Req.TransportError, fn -> Enum.to_list(resp.body) end
    end

    test "a refused connection returns an error and no response" do
      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listen)
      :ok = :gen_tcp.close(listen)

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               "http://127.0.0.1:#{port}/" |> new() |> Req.request(into: :self)
    end

    test "follows a redirect and drops the body of the first response" do
      target = serve_chunks(["arrived"])
      url = serve_endless("302 Found", ["location: #{target}\r\n"])

      resp = url |> new() |> Req.request!(into: :self)
      assert_receive {:closed, _sent}, 5_000
      assert Enum.join(resp.body) == "arrived"
      refute_stream_message()
    end

    for {step, status, headers, options} <- [
          {"a retry", "503 Service Unavailable", [],
           [retry: :safe_transient, retry_delay: 0, max_retries: 1, retry_log_level: false]},
          {"a digest challenge", "401 Unauthorized",
           [~s(www-authenticate: Digest realm="r", nonce="n", qop="auth"\r\n)], [auth: {:digest, "user:pass"}]}
        ] do
      test "#{step} drops the body of the first response, also when other steps wrap the async bodies" do
        wrap = fn {req, resp} -> {req, update_in(resp.body, &Stream.map(&1, fn data -> data end))} end

        req =
          unquote(status)
          |> serve_endless_then_arrived(unquote(headers))
          |> new()
          |> Req.Request.prepend_response_steps(first: wrap)
          |> Req.Request.append_response_steps(last: wrap)

        resp = Req.request!(req, [into: :self] ++ unquote(options))
        assert_receive {:closed, _sent}, 5_000
        assert Enum.join(resp.body) == "arrived"
        refute_stream_message()
      end
    end

    test "a step of the user that repeats the request drops the body of the first response" do
      repeat = fn
        {req, %Req.Response{status: 401}} -> {req, Req.request!(req)}
        state -> state
      end

      req =
        "401 Unauthorized"
        |> serve_endless_then_arrived([])
        |> new()
        |> Req.Request.append_response_steps(repeat: repeat)

      resp = Req.request!(req, into: :self)
      assert_receive {:closed, _sent}, 5_000
      assert Enum.join(resp.body) == "arrived"
      refute_stream_message()
    end

    test "drops the body when a step ends the request with an error" do
      url = serve_endless("302 Found", ["location: /\r\n"])
      assert {:error, %Req.TooManyRedirectsError{}} = url |> new() |> Req.request(into: :self, max_redirects: 0)
      assert_receive {:closed, _sent}, 5_000

      url = serve_endless("500 Internal Server Error", [])
      assert_raise RuntimeError, fn -> url |> new() |> Req.request(into: :self, http_errors: :raise) end
      assert_receive {:closed, _sent}, 5_000

      refute_stream_message()
    end

    test "keeps the stream alive for a step that wraps the async body" do
      wrap = fn {req, resp} -> {req, update_in(resp.body, &Stream.map(&1, fn data -> String.upcase(data) end))} end
      req = ["one", "two"] |> serve_chunks() |> new() |> Req.Request.append_response_steps(wrap: wrap)

      assert Enum.join(Req.request!(req, into: :self).body) == "ONETWO"
    end

    test "a failed request that a step sends of its own leaves the response open" do
      invalid_json = serve_chunks(["{"], headers: ["content-type: application/json\r\n"])

      step = fn {req, resp} ->
        assert {:error, _decode_error} = Req.request(req, url: invalid_json, into: nil)
        {req, resp}
      end

      req = ["one", "two"] |> serve_chunks() |> new() |> Req.Request.append_response_steps(step: step)
      resp = Req.request!(req, into: :self)
      assert receive_body(resp) == "onetwo"
    end

    test "the native task stops when nothing references the response" do
      url = serve_endless()

      # Nothing uses the response after this line.
      assert %Req.Response{status: 200} = url |> new() |> Req.request!(into: :self)
      :erlang.garbage_collect()

      assert_receive {:closed, _sent}, 5_000
    end
  end

  describe "back-pressure" do
    test "a slow function stops the server and keeps the mailbox empty" do
      url = serve_endless()
      test_pid = self()

      fun = fn {:data, _data}, {req, resp} ->
        # Long enough for the server to send far more than the limit below on loopback.
        Process.sleep(300)
        send(test_pid, {:queue, Process.info(self(), :message_queue_len)})
        {:halt, {req, resp}}
      end

      task = Task.async(fn -> url |> new() |> Req.request!(into: fun) end)
      Task.await(task)
      assert_received {:queue, {:message_queue_len, 0}}
      assert_receive {:closed, sent}, 5_000
      assert sent < 32_000_000
    end

    test "a process that parses no message gets one chunk and the server stops" do
      resp = serve_endless() |> new() |> Req.request!(into: :self)
      ref = resp.body.ref
      wait_for_message(ref)
      Process.sleep(300)

      {:messages, messages} = Process.info(self(), :messages)
      assert [{^ref, {:data, _chunk}}] = Enum.filter(messages, &match?({^ref, _message}, &1))

      Req.cancel_async_response(resp)
      assert_receive {:closed, sent}, 5_000
      assert sent < 32_000_000
    end
  end

  describe ":receive_timeout" do
    test "ends a stream that waits for data" do
      url =
        TestServer.serve(fn socket, _request ->
          send_head(socket)
          send_chunk(socket, "one")
          await_close(socket)
        end)

      req = url |> new() |> Req.merge(receive_timeout: 500)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Req.request(req, into: fn _data, acc -> {:cont, acc} end)

      resp = Req.request!(req, into: :self)
      assert {:ok, [data: "one"]} = next_message(resp)
      assert {:error, %Req.TransportError{reason: :timeout}} = next_message(resp)
    end

    test "starts again with each part of a gzip body, also when it decodes to nothing" do
      <<header::binary-size(10), start::binary-size(1), rest::binary>> = :zlib.gzip("body")
      parts = [header, start, rest, header, start, rest]

      url =
        TestServer.serve(fn socket, _request ->
          send_head(socket, "200 OK", ["content-encoding: gzip\r\n"])

          for part <- parts do
            Process.sleep(300)
            send_chunk(socket, part)
          end

          send_end(socket)
        end)

      req = url |> new() |> Req.merge(receive_timeout: 500)
      assert {:ok, %Req.Response{body: "bodybody"}} = Req.request(req)
      assert {:ok, %Req.Response{body: ["body", "body"]}} = Req.request(req, into: [])
    end

    test "leaves out the time in which the consumer works" do
      # Without its last bytes, the gzip decoder returns what it has and waits for more input.
      gzip = :zlib.gzip("onetwo")

      for {headers, parts} <- [
            {[], ["one", "two"]},
            {["content-encoding: gzip\r\n"], [binary_part(gzip, 0, 16), binary_part(gzip, 16, byte_size(gzip) - 16)]}
          ] do
        url =
          TestServer.serve(fn socket, _request ->
            send_head(socket, "200 OK", headers)
            [first, second] = parts
            send_chunk(socket, first)
            Process.sleep(50)
            send_chunk(socket, second)
            send_end(socket)
          end)

        fun = fn {:data, data}, {req, resp} ->
          Process.sleep(800)
          {:cont, {req, update_in(resp.body, &(&1 <> data))}}
        end

        assert {:ok, %Req.Response{body: "onetwo"}} = url |> new() |> Req.request(into: fun, receive_timeout: 500)
      end
    end
  end

  describe ":max_body_size" do
    test "limits a stream only when the request sets it" do
      size = 11 * 1_048_576
      url = serve_chunks(List.duplicate(@chunk, div(size, byte_size(@chunk))))

      count = fn {:data, data}, {req, resp} ->
        {:cont, {req, Req.Response.update_private(resp, :size, byte_size(data), &(&1 + byte_size(data)))}}
      end

      assert %Req.Response{private: %{size: ^size}} = url |> new() |> Req.request!(into: count)
      assert url |> new() |> Req.request!(into: []) |> Map.fetch!(:body) |> IO.iodata_length() == size

      req = new(url, max_body_size: 1_000_000)
      assert {:error, %AdapterError{error: error}} = Req.request(req, into: count)
      assert %Error{message: "response body exceeds max_body_size", details: %{"limit" => 1_000_000}} = error

      resp = Req.request!(req, into: :self)
      assert_raise AdapterError, fn -> Enum.each(resp.body, & &1) end
      refute_stream_message()
    end

    test "keeps its default for a body that the collectable doesn't get" do
      url = serve_endless("500 Internal Server Error", [])
      assert {:error, %AdapterError{error: error}} = url |> new() |> Req.request(into: [])
      assert %Error{message: "response body exceeds max_body_size", details: %{"limit" => 10_485_760}} = error
    end
  end

  test "every member of a gzip body reaches the consumer decoded" do
    body = Enum.map_join(1..3, &:zlib.gzip("member #{&1};")) <> "trailing bytes"
    url = serve_chunks(for(<<byte <- body>>, do: <<byte>>), headers: ["content-encoding: GZip\r\n"])

    assert {:ok, %Req.Response{} = resp} = url |> new() |> Req.request(into: [])
    assert IO.iodata_to_binary(resp.body) == "member 1;member 2;member 3;"
    assert Req.Response.get_header(resp, "content-encoding") == []
    resp = url |> new() |> Req.request!(into: :self)
    assert Enum.join(resp.body) == "member 1;member 2;member 3;"
  end

  test "the cookie jar stores the cookies of a stream before its body ends" do
    jar = CookieJar.new()
    url = serve_endless("200 OK", ["set-cookie: session=abc; Path=/\r\n"])
    url |> new(cookie_jar: jar) |> Req.request!(into: fn _data, acc -> {:halt, acc} end)

    {verify_url, server} = TestServer.start(response: TestServer.build_response(200, [], "ok"))
    verify_url |> new(cookie_jar: jar) |> Req.request!()
    assert TestServer.get_request(server) =~ ~r/cookie:.*session=abc/i
  end

  test "a stream goes through the pool and gives its connection back at the end" do
    test_pid = self()

    url =
      TestServer.serve(fn socket, _request ->
        send(test_pid, {:connection, self()})
        send_chunks(socket, ["one", "two"])
        :keep_alive
      end)

    req = new(url, pool: Pool.new!(impersonate: :chrome_136))
    assert Enum.join(Req.request!(req, into: :self).body) == "onetwo"
    assert {:ok, %Req.Response{}} = Req.request(req, into: [])

    assert_received {:connection, connection}
    assert_received {:connection, ^connection}
  end

  for into <- [:self, :fun] do
    test "the native task stops when the caller of into: #{into} dies" do
      url = serve_endless()
      test_pid = self()

      into =
        case unquote(into) do
          :self -> :self
          :fun -> fn _data, _acc -> wait_for_kill(test_pid) end
        end

      # Another process holds the response, so only the death of the caller can end the task.
      caller =
        spawn(fn ->
          send(test_pid, {:response, url |> new() |> Req.request!(into: into)})
          wait_for_kill(test_pid)
        end)

      assert_receive :waiting, 5_000
      refute_received {:closed, _sent}
      Process.exit(caller, :kill)
      assert_receive {:closed, _sent}, 5_000
    end
  end

  # Calls the adapter as Req 0.8 does, so these tests also run on Req 0.7.
  describe "stream/4" do
    test "passes the status, the headers and each chunk to the function" do
      req = ["one", "two"] |> serve_chunks(status: 404) |> new()

      collect = fn event, resp, acc, state -> {:ok, resp, [event | acc], state + 1} end
      assert {:ok, resp, events, count} = CloakedReq.stream(req, [], collect, 0)

      assert [{:status, 404}, {:headers, headers} | data] = Enum.reverse(events)
      assert {"x-kind", "stream"} in headers
      assert Enum.map_join(data, fn {:data, chunk} -> chunk end) == "onetwo"
      assert count == length(events)
      assert %{status: 404, headers: %{"x-kind" => ["stream"]}, body: nil, request: ^req} = resp
      refute_stream_message()
    end

    # Req reads the body of `into: :self` itself, so the function gets no chunk of it.
    for into <- [nil, :self], event <- [:status, :headers, :data], {into, event} != {:self, :data} do
      test "a function that stops or raises at the #{event} of into: #{inspect(into)} ends the download" do
        req = %{new(serve_endless()) | into: unquote(into)}

        for tag <- [:halt, {:error, %RuntimeError{}}] do
          stop = fn {name, _value}, resp, acc, state ->
            {if(name == unquote(event), do: tag, else: :ok), resp, [name | acc], state}
          end

          run_without_gc(fn ->
            assert {^tag, %Req.Response{}, [unquote(event) | _earlier], :state} =
                     CloakedReq.stream(req, [], stop, :state)

            refute_stream_message()
          end)

          assert_receive {:closed, _sent}, 5_000
        end

        raise_at_event = fn {name, _value}, resp, acc, state ->
          if name == unquote(event), do: raise("boom"), else: {:ok, resp, acc, state}
        end

        run_without_gc(fn ->
          assert_raise RuntimeError, "boom", fn -> CloakedReq.stream(req, nil, raise_at_event, nil) end
          refute_stream_message()
        end)

        assert_receive {:closed, _sent}, 5_000
      end
    end

    test "the response has no headers before their event, as with Finch" do
      # Req's redirect step takes a response with a location that stops at its status for a redirect.
      req = new(serve_chunks([], status: 307, headers: ["location: /\r\n"]))
      stop = fn {:status, 307}, resp, acc, state -> {:halt, resp, acc, state} end

      assert {:halt, %Req.Response{status: 307} = resp, nil, nil} = CloakedReq.stream(req, nil, stop, nil)
      assert Req.Response.get_header(resp, "location") == []
    end

    test "returns the response of into: :self after the headers" do
      req = %{new(serve_chunks(["one", "two"])) | into: :self}
      pass = fn _event, resp, acc, state -> {:ok, resp, acc, state} end

      assert {:ok, %Req.Response{status: 200, body: %Async{}} = resp, nil, nil} = CloakedReq.stream(req, nil, pass, nil)
      assert receive_body(resp) == "onetwo"
      refute_stream_message()
    end

    test "returns the errors of the adapter with the accumulator" do
      pass = fn {name, _value}, resp, acc, state -> {:ok, resp, [name | acc], state} end

      assert {{:error, %Req.TransportError{reason: :closed}}, %Req.Response{status: 200}, [:data, :headers, :status],
              []} =
               "partial" |> serve_broken() |> new() |> CloakedReq.stream([], pass, [])

      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listen)
      :ok = :gen_tcp.close(listen)
      req = new("http://127.0.0.1:#{port}/")

      assert {{:error, %Req.TransportError{reason: :econnrefused}}, %{status: nil, request: ^req}, [], []} =
               CloakedReq.stream(req, [], pass, [])

      req = new("http://127.0.0.1:#{port}/", max_body_size: 0)
      assert {{:error, %AdapterError{}}, %{status: nil, request: ^req}, [], []} = CloakedReq.stream(req, [], pass, [])
    end
  end

  # --- Requests ---

  defp new(url, options \\ []) do
    [url: url, retry: false, redirect_log_level: false] |> Req.new() |> CloakedReq.attach(options)
  end

  defp next_message(resp) do
    assert_receive {ref, _message} = message when ref == resp.body.ref, 5_000
    Req.parse_message(resp, message)
  end

  defp receive_body(resp, acc \\ "") do
    case next_message(resp) do
      {:ok, [data: data]} -> receive_body(resp, acc <> data)
      {:ok, [:done]} -> acc
    end
  end

  # Runs `fun` in a process that lives on and collects no garbage, so only an explicit close ends a stream.
  defp run_without_gc(fun) do
    test_pid = self()

    :erlang.spawn_opt(
      fn ->
        send(test_pid, {:result, fun.()})
        Process.sleep(:infinity)
      end,
      [:link, min_heap_size: 1_000_000, min_bin_vheap_size: 10_000_000]
    )

    assert_receive {:result, result}, 5_000
    result
  end

  # Waits for a message of the stream and leaves it in the mailbox.
  defp wait_for_message(ref) do
    {:messages, messages} = Process.info(self(), :messages)

    if not Enum.any?(messages, &match?({^ref, _message}, &1)) do
      Process.sleep(10)
      wait_for_message(ref)
    end
  end

  defp wait_for_kill(test_pid) do
    send(test_pid, :waiting)
    Process.sleep(:infinity)
  end

  defp refute_stream_message do
    receive do
      {ref, _message} = message when is_reference(ref) -> flunk("a stream left #{inspect(message, limit: 20)}")
    after
      50 -> :ok
    end
  end

  defp recorder, do: %CollectorRecorder{pid: self()}

  # --- Servers ---

  defp serve_chunks(chunks, options \\ []) do
    TestServer.serve(fn socket, _request -> send_chunks(socket, chunks, options) end)
  end

  defp serve_broken(data) do
    TestServer.serve(fn socket, _request ->
      send_head(socket)
      send_chunk(socket, data)
    end)
  end

  # Sends data until the client closes the connection, then reports how much went out.
  defp serve_endless(status \\ "200 OK", headers \\ []) do
    test_pid = self()
    TestServer.serve(fn socket, _request -> send_endless(socket, status, headers, test_pid) end)
  end

  # Answers the first request with an endless body and each later one with "arrived".
  defp serve_endless_then_arrived(status, headers) do
    requests = :atomics.new(1, [])
    test_pid = self()

    TestServer.serve(fn socket, _request ->
      if :atomics.add_get(requests, 1, 1) == 1,
        do: send_endless(socket, status, headers, test_pid),
        else: send_chunks(socket, ["arrived"])
    end)
  end

  defp send_endless(socket, status, headers, test_pid) do
    # The VM waits at its end until each socket has flushed. A client that doesn't read would keep a failed run alive.
    :ok = :inet.setopts(socket, linger: {true, 0})
    send_head(socket, status, headers)
    send(test_pid, {:closed, send_until_closed(socket, 0)})
  end

  defp send_until_closed(socket, sent) do
    case send_chunk(socket, @chunk) do
      :ok -> send_until_closed(socket, sent + byte_size(@chunk))
      {:error, _reason} -> sent
    end
  end

  defp send_chunks(socket, chunks, options \\ []) do
    status = Keyword.get(options, :status, 200)
    send_head(socket, "#{status} Status", ["x-kind: stream\r\n" | Keyword.get(options, :headers, [])])
    Enum.each(chunks, &send_chunk(socket, &1))
    send_end(socket)
  end

  defp send_head(socket, status \\ "200 OK", headers \\ []) do
    :gen_tcp.send(socket, ["HTTP/1.1 ", status, "\r\ntransfer-encoding: chunked\r\n", headers, "\r\n"])
  end

  defp send_chunk(socket, data) do
    :gen_tcp.send(socket, [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"])
  end

  defp send_end(socket), do: :gen_tcp.send(socket, "0\r\n\r\n")

  defp await_close(socket), do: :gen_tcp.recv(socket, 0, 5_000)
end
