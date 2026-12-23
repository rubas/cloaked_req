defmodule CloakedReq.CollectorRecorder do
  @moduledoc false

  # A collectable that sends each command of its collector to `pid`.

  defstruct [:pid]

  defimpl Collectable do
    @spec into(struct()) :: {:acc, (:acc, term() -> :acc)}
    def into(%{pid: pid}) do
      collector = fn :acc, command ->
        send(pid, {:collector, command})
        :acc
      end

      {:acc, collector}
    end
  end
end
