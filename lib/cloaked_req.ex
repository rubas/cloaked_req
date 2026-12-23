defmodule CloakedReq do
  @moduledoc """
  Req adapter powered by Rust `wreq`.

  - `attach/2`: set adapter and merge options
  - `impersonate/2`: set browser profile
  - `run/1`: adapter entry point of Req 0.7
  - `stream/4`: adapter entry point of Req 0.8
  """

  alias CloakedReq.CookieJar
  alias CloakedReq.Error
  alias CloakedReq.Native
  alias CloakedReq.Pool
  alias CloakedReq.Request
  alias CloakedReq.Response
  alias CloakedReq.ResponseStream

  @custom_req_options [
    :cookie_jar,
    :default_headers,
    :header_order,
    :impersonate,
    :insecure_skip_verify,
    :local_address,
    :max_body_size,
    :pool
  ]

  @doc """
  Attaches `CloakedReq` adapter behavior to an existing `Req.Request`.

  Supported adapter-relevant options:

  - `:cookie_jar` - `%CloakedReq.CookieJar{}` for automatic cookie persistence
  - `:connect_options` - Req transport options for `:timeout`, `:proxy`, and `:proxy_headers`.
    `:timeout` (default: 30 s) bounds opening a connection: DNS, TCP, the proxy
    tunnel, and TLS.
  - `:receive_timeout` - Req option (default: 15 s). The README states what it bounds.
  - `:impersonate` - profile atom (e.g. `:chrome_136`, `:"safari_17.4.1"`)
  - `:default_headers` - boolean (default: `true`). `false` keeps the
    profile's TLS and HTTP/2 fingerprint but drops its default headers for
    this request, so the request's own headers take their place (e.g. a
    `fetch()` request without navigation-only headers). wreq still adds
    what the transport needs: `host`, `content-length`, `cookie` from the
    cookie jar, and `accept-encoding` when the request has none
  - `:header_order` - list of header names: the wire order of the request's
    headers (Req keeps headers in a map, which loses order). Headers not in
    the list follow it
  - `:insecure_skip_verify` - boolean
  - `:local_address` - outbound source IP as string, IPv4 tuple, or IPv6 tuple
  - `:max_body_size` - positive integer or `:unlimited` (default: 10 MB); caps
    both the request body (rejected before sending if larger) and the response
    body (truncated to an error once it exceeds the limit). The default doesn't
    apply to a response body that goes to `:into`
  - `:pool` - `%CloakedReq.Pool{}` built with `CloakedReq.Pool.new/1`, routing
    the request through a dedicated, isolated client and connection pool. The
    pool's client governs the impersonation profile, TLS verification, and
    connect timeout, so per-request `:impersonate`, `:insecure_skip_verify`, and
    the `:connect_options` connect timeout are ignored (still validated if
    given). The `:connect_options` proxy, `:local_address`, headers, body,
    `:cookie_jar`, and `:receive_timeout` still apply per request.

  Req's `:into` takes a 2-arity function, a collectable or `:self`, as with Req's
  Finch adapter. It is a field of the request, not an option of `attach/2`, so pass
  it to `Req.new/1` or to the call that sends the request. The README says how a
  stream works.

  ## Examples

      iex> req = Req.new(url: "https://example.com") |> CloakedReq.attach(impersonate: :chrome_136)
      iex> req.adapter
      CloakedReq
      iex> Req.Request.get_option(req, :impersonate)
      :chrome_136
  """
  @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = request, options \\ []) when is_list(options) do
    request
    |> register_options()
    |> Req.Request.merge_options(options)
    |> put_adapter()
    |> use_profile_user_agent()
  end

  @doc """
  Sets the impersonation profile and configures the `CloakedReq` Req adapter.

  ## Examples

      iex> req = Req.new(url: "https://example.com") |> CloakedReq.impersonate(:chrome_136)
      iex> Req.Request.get_option(req, :impersonate)
      :chrome_136
      iex> req.adapter
      CloakedReq
  """
  @spec impersonate(Req.Request.t(), atom()) :: Req.Request.t()
  def impersonate(%Req.Request{} = request, profile), do: attach(request, impersonate: profile)

  @doc """
  Runs the request through the native transport. Req 0.7 calls this as the adapter.

  A timeout, a refused connection, or a closed connection returns
  `%Req.TransportError{}` with the reason `:timeout`, `:econnrefused`, or
  `:closed`, so Req's `:retry` step treats it like a Finch failure. Every other
  failure returns `%CloakedReq.AdapterError{}` and is not retried.

  With `into: :self`, a failure after the response headers arrives as a message,
  and `Req.parse_message/2` returns it as `{:error, exception}`.
  """
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = request) do
    request = ResponseStream.forget(request)

    case native_arguments(request) do
      {:ok, {payload, body, jar_ref, pool_ref}} -> perform(request, payload, body, jar_ref, pool_ref)
      {:error, error} -> {request, Error.to_exception(error)}
    end
  end

  @doc """
  Runs the request through the native transport. Req 0.8 calls this as the adapter.

  `fun` gets the status, the headers and each chunk of the body. The errors are those of `run/1`.
  """
  @spec stream(Req.Request.t(), acc, event_fun, state) :: {tag, Req.Response.t(), acc, state}
        when acc: term(),
             state: term(),
             tag: :ok | :halt | {:error, Exception.t()},
             event_fun: (event :: {atom(), term()}, Req.Response.t(), acc, state -> {tag, Req.Response.t(), acc, state})
  def stream(%Req.Request{} = request, acc, fun, state) when is_function(fun, 4) do
    case native_arguments(request) do
      {:ok, arguments} -> ResponseStream.stream(request, arguments, acc, fun, state)
      {:error, error} -> ResponseStream.failed(request, Error.to_exception(error), acc, state)
    end
  end

  @spec native_arguments(Req.Request.t()) ::
          {:ok, {map(), binary() | nil, reference() | nil, reference() | nil}} | {:error, Error.t()}
  defp native_arguments(request) do
    jar = Req.Request.get_option(request, :cookie_jar, nil)
    pool = Req.Request.get_option(request, :pool, nil)

    with :ok <- validate_cookie_jar(jar),
         :ok <- validate_pool(pool),
         {:ok, {payload, body}} <- Request.to_native_payload(request) do
      {:ok, {payload, body, if(jar, do: jar.ref), if(pool, do: pool.ref)}}
    end
  end

  @spec perform(Req.Request.t(), map(), binary() | nil, reference() | nil, reference() | nil) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  defp perform(%Req.Request{into: nil} = request, payload, body, jar_ref, pool_ref) do
    case Native.perform_request(payload, body, jar_ref, pool_ref) do
      {:ok, response_meta, response_body} -> {request, Response.from_native(response_meta, response_body)}
      {:error, error} -> {request, Error.to_exception(error)}
    end
  end

  defp perform(request, payload, body, jar_ref, pool_ref) do
    ResponseStream.run(request, payload, body, jar_ref, pool_ref)
  end

  @spec validate_cookie_jar(nil | CookieJar.t()) :: :ok | {:error, Error.t()}
  defp validate_cookie_jar(nil), do: :ok
  defp validate_cookie_jar(%CookieJar{}), do: :ok

  defp validate_cookie_jar(_value) do
    {:error, Error.new(:invalid_request, "cookie_jar must be a %CloakedReq.CookieJar{}")}
  end

  @spec validate_pool(nil | Pool.t()) :: :ok | {:error, Error.t()}
  defp validate_pool(nil), do: :ok
  defp validate_pool(%Pool{}), do: :ok

  defp validate_pool(_value) do
    {:error, Error.new(:invalid_request, "pool must be a %CloakedReq.Pool{}")}
  end

  @spec register_options(Req.Request.t()) :: Req.Request.t()
  defp register_options(%Req.Request{} = request) do
    Req.Request.register_options(request, @custom_req_options)
  end

  @spec put_adapter(Req.Request.t()) :: Req.Request.t()
  defp put_adapter(%Req.Request{} = request) do
    %{request | adapter: __MODULE__}
  end

  # Req's `put_user_agent` step defaults the header to `req/<version>`, and a
  # per-request header overrides the client's emulation defaults. That default
  # would put `req/<version>` on the wire next to the profile's `sec-ch-ua`,
  # which is exactly the mismatch this library exists to avoid. Keep the step,
  # drop its default, and let the profile supply the user-agent.
  @spec use_profile_user_agent(Req.Request.t()) :: Req.Request.t()
  defp use_profile_user_agent(%Req.Request{} = request) do
    update_in(request.request_steps, fn steps ->
      Enum.map(steps, fn
        {:put_user_agent, _default} -> {:put_user_agent, &put_explicit_user_agent/1}
        step -> step
      end)
    end)
  end

  @spec put_explicit_user_agent(Req.Request.t()) :: Req.Request.t()
  defp put_explicit_user_agent(%Req.Request{} = request) do
    case Req.Request.get_option(request, :user_agent) do
      nil -> request
      user_agent -> Req.Request.put_new_header(request, "user-agent", user_agent)
    end
  end
end
