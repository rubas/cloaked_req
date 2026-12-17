defmodule CloakedReq do
  @moduledoc """
  Req adapter powered by Rust `wreq`.

  - `attach/2`: set adapter and merge options
  - `impersonate/2`: set browser profile
  - `run/1`: adapter entry point, called by Req
  """

  import Req.Request, only: [get_option: 2]

  alias CloakedReq.AdapterError
  alias CloakedReq.CookieJar
  alias CloakedReq.Error
  alias CloakedReq.Native
  alias CloakedReq.Pool
  alias CloakedReq.Request
  alias CloakedReq.Response

  @custom_req_options [
    :cacertfile,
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

  - `:cacertfile` - trusted local path to a PEM file of CA certificates, up to
    1 MiB. These replace the default roots for this request alone. Chain and
    hostname checks still apply. For reuse, set this option on the pool.
    Cannot be combined with `:pool` or `insecure_skip_verify: true`.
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
    body (truncated to an error once it exceeds the limit)
  - `:pool` - `%CloakedReq.Pool{}` built with `CloakedReq.Pool.new/1`, routing
    the request through a dedicated, isolated client and connection pool. The
    pool's client governs the impersonation profile, TLS verification, and
    connect timeout, so per-request `:impersonate`, `:insecure_skip_verify`, and
    the `:connect_options` connect timeout are ignored (still validated if
    given). The `:connect_options` proxy, `:local_address`, headers, body,
    `:cookie_jar`, and `:receive_timeout` still apply per request.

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
  def impersonate(%Req.Request{} = request, profile) do
    request
    |> register_options()
    |> Req.Request.put_option(:impersonate, profile)
    |> put_adapter()
    |> use_profile_user_agent()
  end

  @doc """
  Runs the request through the native transport. Req calls this as the adapter.

  A timeout, a refused connection, or a closed connection returns
  `%Req.TransportError{}` with the reason `:timeout`, `:econnrefused`, or
  `:closed`, so Req's `:retry` step treats it like a Finch failure. Every other
  failure returns `%CloakedReq.AdapterError{}` and is not retried.
  """
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = request) do
    jar = get_option(request, :cookie_jar)
    pool = get_option(request, :pool)
    path = get_option(request, :cacertfile)

    with :ok <- validate_cookie_jar(jar),
         jar_ref = if(jar, do: jar.ref),
         {:ok, {payload, body}} <- Request.to_native_payload(request),
         {:ok, pool_ref} <- pool_ref(pool, path, payload),
         {:ok, response_meta, response_body} <-
           Native.perform_request(payload, body, jar_ref, pool_ref) do
      {request, Response.from_native(response_meta, response_body)}
    else
      {:error, %Error{type: :transport_error, details: %{"kind" => kind}}} ->
        {request, %Req.TransportError{reason: transport_reason(kind)}}

      {:error, %Error{} = error} ->
        {request, AdapterError.exception(error)}
    end
  end

  @spec transport_reason(String.t()) :: :timeout | :econnrefused | :closed
  defp transport_reason("timeout"), do: :timeout
  defp transport_reason("econnrefused"), do: :econnrefused
  defp transport_reason("closed"), do: :closed

  @spec validate_cookie_jar(nil | CookieJar.t()) :: :ok | {:error, Error.t()}
  defp validate_cookie_jar(nil), do: :ok
  defp validate_cookie_jar(%CookieJar{}), do: :ok

  defp validate_cookie_jar(_value) do
    {:error, Error.new(:invalid_request, "cookie_jar must be a %CloakedReq.CookieJar{}")}
  end

  @spec pool_ref(term(), term(), map()) :: {:ok, reference() | nil} | {:error, Error.t()}
  defp pool_ref(nil, nil, _payload), do: {:ok, nil}
  defp pool_ref(%Pool{ref: ref}, nil, _payload), do: {:ok, ref}

  defp pool_ref(%Pool{}, _path, _payload) do
    {:error, Error.new(:invalid_request, "set cacertfile on the pool instead of the request")}
  end

  # A one-off pool keeps custom roots out of the shared client cache.
  defp pool_ref(nil, path, payload) do
    with {:ok, roots} <- CloakedReq.Roots.load(path, payload.insecure_skip_verify) do
      payload |> Map.put(:pool_idle_timeout_ms, nil) |> Native.new_pool(roots)
    end
  end

  defp pool_ref(_pool, _path, _payload) do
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
    case get_option(request, :user_agent) do
      nil -> request
      user_agent -> Req.Request.put_new_header(request, "user-agent", user_agent)
    end
  end
end
