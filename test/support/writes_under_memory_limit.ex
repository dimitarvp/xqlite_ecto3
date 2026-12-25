defmodule XqliteEcto3.WritesUnderMemoryLimit do
  @moduledoc false

  alias XqliteEcto3.Driver

  @room_for_four_stacks 4 * 268_435_456 + 100_000_000
  @update %XqliteEcto3.Query{statement: "UPDATE t SET n = n + 1"}

  def answers(dir) do
    states = for n <- 1..32, do: connect(Path.join(dir, "#{n}.db"))
    limit_writable_memory(writable_memory() + @room_for_four_stacks)
    tasks = for state <- states, do: Task.async(fn -> for _ <- 1..200, do: update(state) end)
    answers = tasks |> Task.await_many(60_000) |> List.flatten() |> Enum.uniq()
    limit_writable_memory("unlimited")
    Enum.sort(answers)
  end

  defp connect(path) do
    {:ok, state} = Driver.connect(database: path)
    {:ok, _} = XqliteNIF.query(state.conn, "CREATE TABLE t (n INTEGER)", [])
    {:ok, _} = XqliteNIF.query(state.conn, "INSERT INTO t VALUES (0)", [])
    1 = update(state)
    state
  end

  defp update(state) do
    case Driver.handle_execute(@update, [], [], state) do
      {:ok, _query, result, _state} -> result.num_rows
      {_error_or_disconnect, error, _state} -> error.type
    end
  end

  defp limit_writable_memory(limit) do
    {_, 0} = System.cmd("prlimit", ["--pid", System.pid(), "--data=#{limit}:"])
  end

  defp writable_memory do
    {:ok, status} = File.read("/proc/self/status")
    [_line, kilobytes] = Regex.run(~r/^VmData:\s+(\d+) kB$/m, status)
    String.to_integer(kilobytes) * 1024
  end
end
