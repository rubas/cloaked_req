defmodule CloakedReq.CollectorRecorder do
  @moduledoc false

  # A collectable that sends each command of its collector to `pid`. With `raise?`, it raises for data.

  defstruct [:pid, raise?: false]

  defimpl Collectable do
    @spec into(struct()) :: {:acc, (:acc, term() -> :acc)}
    def into(%{pid: pid, raise?: raise?}) do
      collector = fn :acc, command ->
        send(pid, {:collector, command})
        if raise? and match?({:cont, _data}, command), do: raise("collector failed")
        :acc
      end

      {:acc, collector}
    end
  end
end
