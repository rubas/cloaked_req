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

  # The steps of Req that repeat the request themselves.
  @repeating_steps [&Req.Steps.retry/1, &Req.Steps.handle_http_digest/1]
  @replaced_response :cloaked_req_replaced_response

  @doc """
  Runs the request and streams its body to `request.into`.
  """
  @spec run(Req.Request.t(), map(), binary() | nil, reference() | nil, reference() | nil) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = request, payload, body, cookie_jar_ref, pool_ref) do
    {replaced_response, request} = pop_in(request.private[@replaced_response])
    cancel_async(replaced_response)
    token = make_ref()

    case Native.open_stream(payload, body, token, cookie_jar_ref, pool_ref) do
      {:ok, stream} ->
        receive do
          {^token, {:head, meta}} -> into(request.into, request, Response.from_native(meta, ""), stream, token)
          {^token, {:error, native_error}} -> {request, to_exception(native_error)}
        end

      {:error, error} ->
        {request, Error.to_exception(error)}
    end
  end

  defp to_exception(native_error), do: native_error |> Native.to_error() |> Error.to_exception()

  defp into(:self, request, response, stream, token) do
    Native.next_chunk(stream)

    async = %Async{
      pid: self(),
      ref: token,
      stream_fun: &parse_message(stream, &1, &2),
      cancel_fun: &cancel(stream, &1)
    }

    {cancel_dropped(request), %{response | body: async}}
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
  # raises for the status. A chunk would stay in the mailbox and the connection would stay open. So `run_step/2` cancels
  # the response when a step fails or returns another one. For a step of Req that repeats the request, it puts the
  # response into the request, and `run/5` cancels it before the new request starts.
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
  def run_step({request, response}, step) do
    request =
      if step in @repeating_steps,
        do: Req.Request.put_private(request, @replaced_response, response),
        else: request

    {request, result} = apply_step(step, {request, response})
    if dropped?(result, response), do: cancel_async(response)
    {%{request | private: Map.delete(request.private, @replaced_response)}, result}
  catch
    kind, reason ->
      cancel_async(response)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp apply_step(step, state) when is_function(step, 1), do: step.(state)
  defp apply_step({module, function, args}, state), do: apply(module, function, [state | args])

  # A step can also wrap the async body in a stream of its own, so any other body leaves the response alone.
  defp dropped?(%Req.Response{body: %Async{ref: ref}}, %{body: %Async{ref: old_ref}}), do: ref != old_ref
  defp dropped?(result, _response), do: is_exception(result)

  defp cancel_async(%{body: %Async{}} = response), do: Req.cancel_async_response(response)
  defp cancel_async(_response), do: :ok
end
