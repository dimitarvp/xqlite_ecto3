defmodule XqliteEcto3.TimeoutCacheTableTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :capture_log
  @moduletag timeout: 300_000

  defmodule Repo do
    use Ecto.Repo, otp_app: :xqlite_ecto3, adapter: XqliteEcto3
  end

  # At the deadline the pool deletes the statement cache's table, whatever the caller is doing.
  # Busy schedulers and a slow prepare let that fall between two uses of the table.
  test "a query whose deadline falls near a slow prepare answers, and never raises", ctx do
    for n <- 1..(2 * System.schedulers_online()),
        do: start_supervised!(Supervisor.child_spec({Task, &spin/0}, id: n))

    answers =
      1..8
      |> Enum.map(&Task.async(fn -> answers(Path.join(ctx.tmp_dir, "#{&1}.db")) end))
      |> Task.await_many(:infinity)
      |> Enum.concat()

    assert Enum.uniq(answers) -- [:ok, :closed] == []
  end

  defp answers(path) do
    config = [name: nil, database: path, pool_size: 1, queue_target: 5_000, log: false]
    {:ok, pid} = Repo.start_link(config)
    Repo.put_dynamic_repo(pid)
    Repo.query!("CREATE TABLE t (a INTEGER)")
    for n <- 1..500, do: answer(n)
  end

  # No two texts are equal, so every run prepares, and a list this long prepares slowly.
  defp answer(n) do
    list = Enum.map_join(1..4_000, ",", &Integer.to_string(n * 10_000 + &1))

    case Repo.query("SELECT a FROM t WHERE a IN (#{list})", [], timeout: 5) do
      {:ok, _result} -> :ok
      {:error, %DBConnection.ConnectionError{}} -> :closed
    end
  rescue
    error -> {:raised, error.__struct__}
  end

  defp spin do
    Enum.sum(1..5_000)
    spin()
  end
end
