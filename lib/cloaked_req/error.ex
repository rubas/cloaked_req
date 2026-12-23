defmodule CloakedReq.Error do
  @moduledoc """
  Represents explicit error information returned by `CloakedReq`.
  """

  alias CloakedReq.AdapterError

  @enforce_keys [:type, :message]
  defstruct [:type, :message, details: %{}]

  @type type :: :invalid_request | :transport_error | :nif_panic

  @type t :: %__MODULE__{
          type: type(),
          message: String.t(),
          details: map()
        }

  @doc """
  Builds a structured error value.

  ## Examples

      iex> err = CloakedReq.Error.new(:invalid_request, "missing url")
      iex> err.type
      :invalid_request
  """
  @spec new(type(), String.t(), map()) :: t()
  def new(type, message, details \\ %{}) when is_atom(type) and is_binary(message) and is_map(details) do
    %__MODULE__{type: type, message: message, details: details}
  end

  @doc """
  Formats an error into a user-facing string.

  ## Examples

      iex> CloakedReq.Error.new(:invalid_request, "missing url") |> CloakedReq.Error.format()
      "invalid_request: missing url"
  """
  @spec format(t()) :: String.t()
  def format(%__MODULE__{type: type, message: message}) do
    "#{type}: #{message}"
  end

  @doc """
  Converts an error into the exception that the adapter returns.

  A timeout, a refused connection, or a closed connection becomes `%Req.TransportError{}`, which Req's `:retry` step
  retries. Every other error becomes `%CloakedReq.AdapterError{}`.
  """
  @spec to_exception(t()) :: Exception.t()
  def to_exception(%__MODULE__{type: :transport_error, details: %{"kind" => kind}}) do
    %Req.TransportError{reason: transport_reason(kind)}
  end

  def to_exception(%__MODULE__{} = error), do: AdapterError.exception(error)

  @spec transport_reason(String.t()) :: :timeout | :econnrefused | :closed
  defp transport_reason("timeout"), do: :timeout
  defp transport_reason("econnrefused"), do: :econnrefused
  defp transport_reason("closed"), do: :closed
end
