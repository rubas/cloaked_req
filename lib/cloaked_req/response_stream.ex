defmodule CloakedReq.ResponseStream do
  @moduledoc """
  Streams a response body to the target of Req's `:into` option, like Req's Finch adapter.

  The native task reads the body only when this module asks for the next chunk, and then it sends one message. So a slow
  consumer slows the download down, and at most one chunk waits in the mailbox.

  - A 2-arity function gets each chunk. A halt, an exception and a wrong return value close the native stream.
  - A collectable gets a body with status 200. Any other body becomes the `body` of the response.
  - `:self` returns a `%Req.Response.Async{}`. Its `stream_fun` asks for the next chunk when it parses one, and its
    `cancel_fun` closes the native stream and removes its message from the mailbox.
  """

  alias CloakedReq.Error
  alias CloakedReq.Native
  alias CloakedReq.Response
  alias Req.Response.Async

  # The key of the open async response in the `private` map of its request.
  @open_stream :cloaked_req_open_stream

  @doc """
  Forgets the open stream of an earlier run of the request, so that this run doesn't close it.
  """
  @spec forget(Req.Request.t()) :: Req.Request.t()
  def forget(%Req.Request{} = request), do: update_in(request.private, &Map.delete(&1, @open_stream))

  @doc """
  Runs the request and streams its body to `request.into`.
  """
  @spec run(Req.Request.t(), map(), binary() | nil, reference() | nil, reference() | nil) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = request, payload, body, cookie_jar_ref, pool_ref) do
    case open(payload, body, cookie_jar_ref, pool_ref) do
      {:ok, meta, stream, token} -> into(request.into, request, Response.from_native(meta, ""), stream, token)
      {:error, exception} -> {request, exception}
    end
  end

  @doc """
  Runs the request for the adapter contract of Req 0.8. Req collects the body itself, so only `into: :self` matters here.
  """
  @spec stream(
          Req.Request.t(),
          {map(), binary() | nil, reference() | nil, reference() | nil},
          term(),
          (tuple(), Req.Response.t(), term(), term() -> tuple()),
          term()
        ) :: {:ok | :halt | {:error, Exception.t()}, Req.Response.t(), term(), term()}
  def stream(%Req.Request{} = request, {payload, body, cookie_jar_ref, pool_ref}, acc, fun, state) do
    case open(payload, body, cookie_jar_ref, pool_ref) do
      {:ok, meta, stream, token} ->
        # As with Finch, the response gets its headers only with the event. Req's redirect step looks for a location.
        response = %{meta | headers: []} |> Response.from_native(nil) |> put_request(request)
        emit(request.into, meta, {:ok, response, acc, state}, fun, stream, token)

      {:error, exception} ->
        failed(request, exception, acc, state)
    end
  end

  @doc """
  The result of `stream/5` for a request without a response.
  """
  @spec failed(Req.Request.t(), Exception.t(), term(), term()) :: {{:error, Exception.t()}, struct(), term(), term()}
  def failed(request, exception, acc, state) do
    {{:error, exception}, put_request(Req.Response.new(status: nil, body: nil), request), acc, state}
  end

  # The struct of Req 0.7 has no `:request` field.
  defp put_request(response, request), do: Map.put(response, :request, request)

  defp emit(:self, meta, result, fun, stream, token) do
    case emit_head(meta, result, fun) do
      {:ok, response, acc, state} ->
        {:ok, %{response | body: async(stream, token)}, acc, state}

      stopped ->
        Native.close_stream(stream)
        stopped
    end
  catch
    kind, reason ->
      Native.close_stream(stream)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp emit(_into, meta, result, fun, stream, token) do
    with {:ok, _response, _acc, _state} = result <- emit_head(meta, result, fun) do
      push = fn event, {:ok, response, acc, state} ->
        case fun.(event, response, acc, state) do
          {:ok, _response, _acc, _state} = result -> {:cont, result}
          stopped -> {:halt, stopped}
        end
      end

      case reduce(stream, token, result, push) do
        {:ok, result} -> result
        {:error, exception, {:ok, response, acc, state}} -> {{:error, exception}, response, acc, state}
      end
    end
  after
    Native.close_stream(stream)
  end

  defp emit_head(meta, {:ok, response, acc, state}, fun) do
    with {:ok, response, acc, state} <- fun.({:status, meta.status}, response, acc, state) do
      fun.({:headers, meta.headers}, %{response | headers: Response.from_native(meta, nil).headers}, acc, state)
    end
  end

  defp open(payload, body, cookie_jar_ref, pool_ref) do
    token = make_ref()

    case Native.open_stream(payload, body, token, cookie_jar_ref, pool_ref) do
      {:ok, stream} ->
        receive do
          {^token, {:head, meta}} -> {:ok, meta, stream, token}
          {^token, {:error, native_error}} -> {:error, to_exception(native_error)}
        end

      {:error, error} ->
        {:error, Error.to_exception(error)}
    end
  end

  defp to_exception(native_error), do: native_error |> Native.to_error() |> Error.to_exception()

  defp async(stream, token) do
    Native.next_chunk(stream)

    %Async{
      pid: self(),
      ref: token,
      stream_fun: &parse_message(stream, &1, &2),
      cancel_fun: &cancel(stream, &1)
    }
  end

  defp into(:self, request, response, stream, token) do
    async = async(stream, token)
    {request |> Req.Request.put_private(@open_stream, async) |> cancel_dropped(), %{response | body: async}}
  end

  defp into(into, request, response, stream, token) do
    collect(into, request, response, stream, token)
  after
    Native.close_stream(stream)
  end

  defp collect(fun, request, response, stream, token) when is_function(fun, 2) do
    case reduce(stream, token, {request, response}, fun) do
      {:ok, {request, response}} -> {request, response}
      {:error, exception, {request, _response}} -> {request, exception}
    end
  end

  defp collect(collectable, request, response, stream, token) do
    target = if response.status == 200, do: collectable, else: ""
    {acc, collector} = Collectable.into(target)

    # Like `Enum.into/2`, lets a collector that raises clean up, for example close its file.
    push = fn {:data, data}, acc ->
      try do
        {:cont, collector.(acc, {:cont, data})}
      catch
        kind, reason ->
          collector.(acc, :halt)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end

    case reduce(stream, token, acc, push) do
      {:ok, acc} ->
        {request, %{response | body: collector.(acc, :done)}}

      {:error, exception, acc} ->
        collector.(acc, :halt)
        {request, exception}
    end
  end

  # Asks for a chunk only after `fun` handled the last one. So no message is on its way when `fun` halts or raises.
  defp reduce(stream, token, acc, fun) do
    Native.next_chunk(stream)

    receive do
      {^token, {:data, data}} ->
        case fun.({:data, data}, acc) do
          {:cont, acc} -> reduce(stream, token, acc, fun)
          {:halt, acc} -> {:ok, acc}
          other -> raise ArgumentError, "expected {:cont, acc} or {:halt, acc}, got: #{inspect(other)}"
        end

      {^token, :done} ->
        {:ok, acc}

      {^token, {:error, native_error}} ->
        {:error, to_exception(native_error), acc}
    end
  end

  defp parse_message(stream, token, {token, {:data, data}}) do
    Native.next_chunk(stream)
    {:ok, [data: data]}
  end

  defp parse_message(_stream, token, {token, :done}), do: {:ok, [:done]}
  defp parse_message(_stream, token, {token, {:error, native_error}}), do: {:error, to_exception(native_error)}
  defp parse_message(_stream, _token, _message), do: :unknown

  # The native task sends nothing after `close_stream` returns, so the mailbox stays clean.
  defp cancel(stream, token) do
    Native.close_stream(stream)
    flush(token)
  end

  defp flush(token) do
    receive do
      {^token, _message} -> flush(token)
    after
      0 -> :ok
    end
  end

  # Req drops an async response without a cancel when it retries, answers a digest challenge, gives up on redirects or
  # raises for the status. A chunk would stay in the mailbox and the connection would stay open. So `run_step/2` runs
  # each response step and cancels the open response when the step fails or returns another one.
  defp cancel_dropped(request) do
    update_in(request.response_steps, fn steps ->
      Enum.map(steps, fn
        {_name, {__MODULE__, :run_step, _step}} = wrapped -> wrapped
        {name, step} -> {name, {__MODULE__, :run_step, [step]}}
      end)
    end)
  end

  @doc false
  @spec run_step({Req.Request.t(), Req.Response.t()}, (term() -> term()) | {module(), atom(), [term()]}) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run_step({request, _response} = state, step) do
    old = request.private[@open_stream]

    try do
      {request, result} = apply_step(step, state)
      open = open_stream(request, result)
      cancel_replaced(old, open)
      {Req.Request.put_private(request, @open_stream, open), result}
    catch
      kind, reason ->
        cancel_replaced(old, nil)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp apply_step(step, state) when is_function(step, 1), do: step.(state)
  defp apply_step({module, function, args}, state), do: apply(module, function, [state | args])

  # A step that repeats the request returns the request or the response of the new run. A step can also wrap the async
  # body in a stream of its own, so any other body belongs to the stream of the request.
  defp open_stream(_request, %Req.Response{body: %Async{} = async}), do: async
  defp open_stream(request, %Req.Response{}), do: request.private[@open_stream]
  defp open_stream(_request, _exception), do: nil

  defp cancel_replaced(%Async{ref: ref}, %Async{ref: ref}), do: :ok
  defp cancel_replaced(%Async{} = old, _open), do: old.cancel_fun.(old.ref)
  defp cancel_replaced(nil, _open), do: :ok
end
