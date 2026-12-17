defmodule CloakedReq.Roots do
  @moduledoc false

  alias CloakedReq.Error

  @limit 1_048_576
  @begin_cert "-----BEGIN CERTIFICATE-----"
  @end_cert "\n-----END CERTIFICATE-----"

  @spec load(term(), boolean()) :: {:ok, nil | nonempty_list(binary())} | {:error, Error.t()}
  def load(nil, _skip), do: {:ok, nil}
  def load(_path, true), do: invalid("cannot be combined with insecure_skip_verify")

  def load(path, false) when is_binary(path) and path != "" do
    with {:ok, %File.Stat{type: :regular} = stat} <- File.stat(path),
         {:ok, file} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        read(file, stat)
      after
        :file.close(file)
      end
    else
      _ -> invalid("must be a readable regular file")
    end
  end

  def load(_, false), do: invalid("must be a non-empty path")

  defp read(file, %File.Stat{major_device: device, inode: inode}) do
    with {:ok, info} <- :file.read_file_info(file),
         %File.Stat{type: :regular, major_device: ^device, inode: ^inode, size: size} <- File.Stat.from_record(info),
         true <- size <= @limit,
         {:ok, data} when byte_size(data) == size <- :file.read(file, size + 1) do
      parse(String.trim_leading(data), [])
    else
      :eof -> parse("", [])
      _ -> invalid("must be a stable, readable file of at most 1 MiB")
    end
  end

  defp parse(<<@begin_cert, rest::binary>>, certs) do
    with [newline, rest] when newline in ["", "\r"] <- :binary.split(rest, "\n"),
         [body, tail] <- :binary.split(rest, @end_cert),
         true <- tail == "" or String.starts_with?(tail, ["\n", "\r\n"]),
         {:ok, der} <- Base.decode64(body, ignore: :whitespace),
         true <- single_sequence?(der) do
      parse(String.trim_leading(tail), [der | certs])
    else
      _ -> invalid("contains an invalid PEM certificate")
    end
  end

  defp parse("", []), do: invalid("must contain at least one PEM certificate")
  defp parse("", [_ | _] = certs), do: {:ok, certs}
  defp parse(_, _), do: invalid("must contain only PEM certificates")

  # The native certificate decoder accepts trailing bytes. Require exactly
  # one DER sequence per block before asking it to parse the certificate.
  defp single_sequence?(<<0x30, size, _::binary-size(size)>>) when size < 128, do: true

  defp single_sequence?(<<0x30, 1::1, n::7, size::unit(8)-size(n), _::binary-size(size)>>)
       when n in 1..3 and size >= 128, do: true

  defp single_sequence?(_), do: false

  defp invalid(reason), do: {:error, Error.new(:invalid_request, "cacertfile " <> reason)}
end
