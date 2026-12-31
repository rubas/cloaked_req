defmodule CloakedReq.Request do
  @moduledoc """
  Converts a `Req.Request` into the metadata map and body expected by the Rust NIF.

  Validates and normalizes all adapter options (impersonate, timeouts, proxy,
  body size, TLS verification). The metadata map is passed to `CloakedReq.Native`;
  the body is passed as a raw binary.
  """

  import Req.Request, only: [get_option: 2, get_option: 3]

  alias CloakedReq.Error

  @max_u64 0xFFFF_FFFF_FFFF_FFFF
  @default_max_body_size 10_485_760
  @default_connect_timeout 30_000
  @supported_connect_options [:timeout, :proxy, :proxy_headers]

  @doc """
  Builds a native payload tuple from a `Req.Request`.

  Validates the request (URL scheme, body encoding, adapter options) and returns
  `{:ok, {metadata_map, body_binary}}` or `{:error, %CloakedReq.Error{}}`.
  """
  @spec to_native_payload(Req.Request.t()) :: {:ok, {map(), binary() | nil}} | {:error, Error.t()}
  def to_native_payload(%Req.Request{} = request) do
    with :ok <- validate_into(request.into),
         :ok <- validate_url(request.url),
         {:ok, max_body_size} <-
           normalize_max_body_size(get_option(request, :max_body_size, @default_max_body_size)),
         {:ok, body} <- normalize_body(request.body, max_body_size),
         {:ok, client_options} <- normalize_client_options(request),
         {:ok, receive_timeout} <-
           normalize_positive_u64(get_option(request, :receive_timeout, 15_000), "receive_timeout"),
         {:ok, connect_options} <-
           normalize_connect_options(get_option(request, :connect_options, [])),
         {:ok, local_address} <-
           normalize_local_address(get_option(request, :local_address)) do
      {:ok,
       {Map.merge(
          %{
            method: request.method |> to_string() |> String.upcase(),
            url: URI.to_string(request.url),
            host: request.url.host,
            headers: Req.get_headers_list(request),
            receive_timeout_ms: receive_timeout,
            connect_timeout_ms: connect_options.timeout,
            proxy: connect_options.proxy,
            local_address: local_address
          },
          Map.merge(client_options, response_limits(request, max_body_size))
        ), body}}
    end
  end

  @spec validate_into(term()) :: :ok | {:error, Error.t()}
  defp validate_into(into) when into in [nil, :self] or is_function(into, 2), do: :ok

  defp validate_into(into) do
    if Collectable.impl_for(into) do
      :ok
    else
      {:error, Error.new(:invalid_request, "into must be a 2-arity function, a collectable or :self")}
    end
  end

  @spec validate_url(URI.t()) :: :ok | {:error, Error.t()}
  defp validate_url(%URI{scheme: scheme, host: host, path: path})
       when scheme in ["http", "https"] and is_binary(host) do
    # URI.to_string/1 raises on a host with a relative path.
    if path in [nil, ""] or String.starts_with?(path, "/") do
      :ok
    else
      {:error, Error.new(:invalid_request, "url path must start with a slash")}
    end
  end

  defp validate_url(_uri) do
    {:error, Error.new(:invalid_request, "url must be an absolute http(s) URL")}
  end

  @spec normalize_max_body_size(term()) :: {:ok, pos_integer() | nil} | {:error, Error.t()}
  defp normalize_max_body_size(:unlimited), do: {:ok, nil}
  defp normalize_max_body_size(value), do: normalize_positive_u64(value, "max_body_size", " or :unlimited")

  # The default limit protects the memory of the caller. So it applies to a body that ends up in `response.body`, but not
  # to one that `:into` takes in chunks. A limit that the caller sets applies to both.
  @spec response_limits(Req.Request.t(), pos_integer() | nil) ::
          %{max_body_size_bytes: pos_integer() | nil, max_other_body_size_bytes: pos_integer() | nil}
  defp response_limits(request, max) do
    streamed_max = if Req.Request.fetch_option(request, :max_body_size) == :error, do: nil, else: max

    case request.into do
      nil ->
        %{max_body_size_bytes: max, max_other_body_size_bytes: max}

      into when into == :self or is_function(into) ->
        %{max_body_size_bytes: streamed_max, max_other_body_size_bytes: streamed_max}

      # A collectable gets only a body with status 200.
      _collectable ->
        %{max_body_size_bytes: streamed_max, max_other_body_size_bytes: max}
    end
  end

  @spec normalize_body(term(), pos_integer() | nil) :: {:ok, nil | binary()} | {:error, Error.t()}
  defp normalize_body(nil, _max), do: {:ok, nil}

  defp normalize_body(body, max) do
    size = :erlang.iolist_size(body)

    if max && size > max do
      {:error, Error.new(:invalid_request, "request body exceeds max_body_size", %{"size" => size, "limit" => max})}
    else
      {:ok, IO.iodata_to_binary(body)}
    end
  rescue
    ArgumentError ->
      {:error, Error.new(:invalid_request, "request body must be binary or iodata")}
  end

  @doc """
  Normalizes an `:impersonate` profile option to the string the NIF expects.

  Shared by the request bridge and `CloakedReq.Pool`. Returns `{:ok, nil}` for
  no profile, `{:ok, name}` for a profile atom, or an `:invalid_request` error.
  """
  @spec normalize_impersonate(term()) :: {:ok, nil | String.t()} | {:error, Error.t()}
  def normalize_impersonate(nil), do: {:ok, nil}
  def normalize_impersonate(value) when is_atom(value), do: {:ok, Atom.to_string(value)}

  def normalize_impersonate(_value) do
    {:error, Error.new(:invalid_request, "impersonate must be a profile atom")}
  end

  # The options that shape the fingerprint: the profile, whether its default
  # headers are sent, the header order, and TLS verification.
  @spec normalize_client_options(Req.Request.t()) ::
          {:ok,
           %{
             emulation: nil | String.t(),
             default_headers: boolean(),
             header_order: nil | [String.t()],
             insecure_skip_verify: boolean()
           }}
          | {:error, Error.t()}
  defp normalize_client_options(request) do
    with {:ok, emulation} <- normalize_impersonate(get_option(request, :impersonate)),
         {:ok, default_headers} <- normalize_default_headers(get_option(request, :default_headers, true)),
         {:ok, header_order} <- normalize_header_order(get_option(request, :header_order)),
         {:ok, insecure_skip_verify} <-
           normalize_insecure_skip_verify(get_option(request, :insecure_skip_verify, false)) do
      {:ok,
       %{
         emulation: emulation,
         default_headers: default_headers,
         header_order: header_order,
         insecure_skip_verify: insecure_skip_verify
       }}
    end
  end

  @spec normalize_default_headers(term()) :: {:ok, boolean()} | {:error, Error.t()}
  defp normalize_default_headers(value) when is_boolean(value), do: {:ok, value}

  defp normalize_default_headers(_value) do
    {:error, Error.new(:invalid_request, "default_headers must be a boolean")}
  end

  # Lowercases the names, like the names Req stores.
  @spec normalize_header_order(term()) :: {:ok, nil | [String.t()]} | {:error, Error.t()}
  defp normalize_header_order(nil), do: {:ok, nil}

  defp normalize_header_order(names) when is_list(names) do
    if Enum.all?(names, &header_name?/1) do
      {:ok, Enum.map(names, &String.downcase/1)}
    else
      {:error, Error.new(:invalid_request, "header_order must be a list of header names")}
    end
  end

  defp normalize_header_order(_value) do
    {:error, Error.new(:invalid_request, "header_order must be a list of header names")}
  end

  # RFC 9110 token. wreq drops a name it cannot parse from the order without an error.
  @spec header_name?(term()) :: boolean()
  defp header_name?(name), do: is_binary(name) and name =~ ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

  @spec normalize_connect_options(term()) ::
          {:ok, %{timeout: pos_integer(), proxy: nil | map()}} | {:error, Error.t()}
  defp normalize_connect_options(nil), do: {:ok, %{timeout: @default_connect_timeout, proxy: nil}}

  defp normalize_connect_options(options) when is_list(options) do
    if Keyword.keyword?(options) do
      with :ok <- validate_connect_option_keys(options),
           {:ok, timeout} <- normalize_connect_timeout(Keyword.get(options, :timeout, @default_connect_timeout)),
           {:ok, proxy} <- normalize_proxy(Keyword.get(options, :proxy), Keyword.get(options, :proxy_headers, [])) do
        {:ok, %{timeout: timeout, proxy: proxy}}
      end
    else
      {:error, Error.new(:invalid_request, "connect_options must be a keyword list")}
    end
  end

  defp normalize_connect_options(_value) do
    {:error, Error.new(:invalid_request, "connect_options must be a keyword list")}
  end

  @spec validate_connect_option_keys(keyword()) :: :ok | {:error, Error.t()}
  defp validate_connect_option_keys(options) do
    unsupported =
      options
      |> Keyword.keys()
      |> Enum.uniq()
      |> Enum.reject(&(&1 in @supported_connect_options))

    case unsupported do
      [] ->
        :ok

      keys ->
        names = Enum.map_join(keys, ", ", &inspect/1)
        {:error, Error.new(:invalid_request, "unsupported connect_options for CloakedReq adapter: #{names}")}
    end
  end

  @doc """
  Normalizes a positive-integer connect timeout in milliseconds.

  Shared by the request bridge and `CloakedReq.Pool`; `field` names the option
  in the error message so each caller reports its own option name.
  """
  @spec normalize_connect_timeout(term(), String.t()) :: {:ok, pos_integer()} | {:error, Error.t()}
  def normalize_connect_timeout(value, field \\ "connect_options timeout"), do: normalize_positive_u64(value, field)

  @doc false
  @spec normalize_positive_u64(term(), String.t(), String.t()) :: {:ok, pos_integer()} | {:error, Error.t()}
  def normalize_positive_u64(value, field, suffix \\ "")

  def normalize_positive_u64(value, _field, _suffix) when value in 1..@max_u64, do: {:ok, value}

  def normalize_positive_u64(value, field, _suffix) when is_integer(value) and value > @max_u64 do
    {:error, Error.new(:invalid_request, "#{field} must be at most #{@max_u64}")}
  end

  def normalize_positive_u64(_value, field, suffix) do
    {:error, Error.new(:invalid_request, "#{field} must be a positive integer#{suffix}")}
  end

  @spec normalize_proxy(term(), term()) :: {:ok, nil | map()} | {:error, Error.t()}
  defp normalize_proxy(nil, []), do: {:ok, nil}

  defp normalize_proxy(nil, _headers) do
    {:error, Error.new(:invalid_request, "connect_options proxy_headers require proxy")}
  end

  defp normalize_proxy({scheme, host, port, []}, headers)
       when scheme in [:http, :https] and is_binary(host) and is_integer(port) and port > 0 do
    host = if String.contains?(host, ":") and not String.starts_with?(host, "["), do: "[#{host}]", else: host

    with {:ok, proxy_headers} <- normalize_proxy_headers(headers) do
      {:ok, %{url: "#{scheme}://#{host}:#{port}", headers: proxy_headers}}
    end
  end

  defp normalize_proxy({_scheme, _host, _port, _opts}, _headers) do
    {:error, Error.new(:invalid_request, "connect_options proxy options are not supported by CloakedReq adapter")}
  end

  defp normalize_proxy(_value, _headers) do
    {:error, Error.new(:invalid_request, "connect_options proxy must be {:http | :https, host, port, []}")}
  end

  @spec normalize_proxy_headers(term()) :: {:ok, [{String.t(), binary()}]} | {:error, Error.t()}
  defp normalize_proxy_headers(headers) when is_list(headers) do
    if Enum.all?(headers, &match?({name, value} when is_binary(name) and is_binary(value), &1)) do
      {:ok, headers}
    else
      {:error, Error.new(:invalid_request, "connect_options proxy_headers must be binary header pairs")}
    end
  end

  defp normalize_proxy_headers(_headers) do
    {:error, Error.new(:invalid_request, "connect_options proxy_headers must be a list")}
  end

  @doc """
  Normalizes the `:insecure_skip_verify` option to a boolean.

  Shared by the request bridge and `CloakedReq.Pool`. Returns `{:ok, boolean}`
  or an `:invalid_request` error.
  """
  @spec normalize_insecure_skip_verify(term()) :: {:ok, boolean()} | {:error, Error.t()}
  def normalize_insecure_skip_verify(value) when is_boolean(value), do: {:ok, value}

  def normalize_insecure_skip_verify(_value) do
    {:error, Error.new(:invalid_request, "insecure_skip_verify must be a boolean")}
  end

  @spec normalize_local_address(term()) :: {:ok, nil | String.t()} | {:error, Error.t()}
  defp normalize_local_address(nil), do: {:ok, nil}

  defp normalize_local_address(addr) when is_tuple(addr), do: ntoa_to_string(addr)

  # :inet.parse_address/1 accepts an IPv6 scope such as "%eth0" and drops it, so reject it here.
  defp normalize_local_address(value) when is_binary(value) do
    with false <- String.contains?(value, "%"),
         {:ok, addr} <- value |> :binary.bin_to_list() |> :inet.parse_address() do
      ntoa_to_string(addr)
    else
      _ -> {:error, Error.new(:invalid_request, "local_address is not a valid IP address")}
    end
  end

  defp normalize_local_address(_value) do
    {:error, Error.new(:invalid_request, "local_address must be an IP address string or tuple")}
  end

  @spec ntoa_to_string(tuple()) :: {:ok, String.t()} | {:error, Error.t()}
  defp ntoa_to_string(addr) do
    case :inet.ntoa(addr) do
      {:error, _} -> {:error, Error.new(:invalid_request, "local_address is not a valid IP address")}
      charlist -> {:ok, List.to_string(charlist)}
    end
  end
end
