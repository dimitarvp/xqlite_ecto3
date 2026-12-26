defmodule XqliteEcto3.ConnectLimitsLawTest do
  @moduledoc """
  The repo option `:limits` holds on every pooled connection, and xqlite judges it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Ecto.Query

  alias XqliteEcto3.Driver

  defmodule Repo do
    use Ecto.Repo, otp_app: :xqlite_ecto3, adapter: XqliteEcto3
  end

  @moduletag :tmp_dir
  @modes [:readwrite, :readonly]
  @defaults [expr_depth: 200, compound_select: 120, trigger_depth: 100, like_pattern_length: 2000]
  @raised [expr_depth: 400, compound_select: 200, trigger_depth: 200, like_pattern_length: 3000]
  @names ~w(length sql_length column expr_depth compound_select vdbe_op function_arg attached
            like_pattern_length variable_number trigger_depth worker_threads parser_depth schema
            trigger_steps ctes)a

  setup %{tmp_dir: dir}, do: %{path: Path.join(dir, "limits.db")}

  property "a connection has the limits given and xqlite's own for the rest", %{path: path} do
    :ok = XqliteEcto3.storage_up(database: path)

    check all(limits <- given_limits(), mode <- StreamData.member_of(@modes), max_runs: 2000) do
      opts = [database: path, mode: mode, limits: Map.to_list(limits)]
      assert {:ok, state} = Driver.connect(opts)
      assert Map.new(in_force(state.conn)) == @defaults |> Map.new() |> Map.merge(limits)
      assert :ok = Driver.disconnect(:read_back, state)
    end
  end

  property "limits xqlite refuses fail the connect under its own reason" do
    check all({limits, type, details} <- refused_limits(), max_runs: 2000) do
      assert {:error, %XqliteEcto3.Error{type: ^type, details: ^details}} =
               Driver.connect(database: ":memory:", limits: limits)
    end
  end

  property "a limit connects up to SQLite's own maximum and is refused above it" do
    maximums = Enum.map(@names, &{&1, in_force_after(&1, 2 ** 31 - 1)})

    check all({name, maximum, value} <- around_a_maximum(maximums), max_runs: 2000) do
      connect = Driver.connect(database: ":memory:", limits: [{name, value}])

      if value > maximum do
        refused = %{category: name, value: value, in_force: maximum}

        assert {:error, %XqliteEcto3.Error{type: :invalid_limit_value, details: ^refused}} =
                 connect
      else
        assert {:ok, state} = connect
        assert {:ok, ^value} = Xqlite.get_limit(state.conn, name)
        assert :ok = Driver.disconnect(:read_back, state)
      end
    end
  end

  test "a limit SQLite would lower or raise is refused with the value it keeps" do
    for {name, value, in_force} <- [{:trigger_depth, 5_000, 1_000}, {:length, 1, 30}] do
      assert {:error, %XqliteEcto3.Error{type: :invalid_limit_value, details: details}} =
               Driver.connect(database: ":memory:", limits: [{name, value}])

      assert details == %{category: name, value: value, in_force: in_force}
    end
  end

  test "every connection of the pool has the limits of the configuration", %{path: path} do
    start_supervised!({Repo, database: path, pool_size: 3, limits: @raised})
    test = self()

    hold = fn conn ->
      send(test, {:held, conn, in_force(conn)})
      receive do: (:release -> :ok)
    end

    holders = for _ <- 1..3, do: Task.async(fn -> XqliteEcto3.with_xqlite(Repo, hold) end)
    held = for _ <- 1..3, do: assert_receive({:held, _conn, @raised}, 30_000)
    Enum.each(holders, &send(&1.pid, :release))
    Task.await_many(holders)
    assert length(Enum.uniq(held)) == 3
  end

  test "a query past a default limit fails, and runs with the limit raised", %{path: path} do
    ids = from(t in "t", select: t.id)
    any_id = Enum.reduce(1..250, ids, &or_where(&2, [t], t.id == ^&1))
    selects = Enum.reduce(2..130, ids, fn _, query -> union_all(query, ^ids) end)
    long_like = where(ids, [t], like(t.id, ^String.duplicate("1", 2100)))
    delete = fn -> Repo.delete_all(where("t", [t], t.id == 1)) end
    reads = for query <- [any_id, selects, long_like], do: fn -> Repo.all(query) end

    start_supervised!({Repo, database: path, pool_size: 1})
    Repo.query!("CREATE TABLE t (id INTEGER PRIMARY KEY, up REFERENCES t ON DELETE CASCADE)")
    for id <- 1..150, do: Repo.query!("INSERT INTO t VALUES (?1, nullif(?1 - 1, 0))", [id])

    for run <- reads ++ [delete] do
      assert %{type: :sqlite_failure, details: %{code: 1}} = assert_raise(XqliteEcto3.Error, run)
    end

    :ok = stop_supervised(Repo)
    start_supervised!({Repo, database: path, pool_size: 1, limits: @raised})
    for run <- reads ++ [delete], do: run.()
    assert Repo.all(ids) == []
  end

  test "a file with a deeper stored definition connects with the limit raised", %{path: path} do
    check = Enum.map_join(1..300, " OR ", &"x = #{&1}")
    {:ok, state} = Driver.connect(database: path, limits: @raised)
    {:ok, _} = XqliteNIF.query(state.conn, "CREATE TABLE deep (x, CHECK (#{check}))", [])
    :ok = Driver.disconnect(:seeded, state)

    assert {:error, %XqliteEcto3.Error{type: :cannot_execute_pragma, details: %{code: 11}}} =
             Driver.connect(database: path)

    assert {:ok, state} = Driver.connect(database: path, limits: @raised)
    assert :ok = Driver.disconnect(:opened, state)
  end

  # What SQLite keeps as given. At an :expr_depth of 1 a read-only connect reads no schema.
  defp given_limits do
    [expr_depth: 1000, compound_select: 500, trigger_depth: 1000, like_pattern_length: 50_000]
    |> Map.new(fn {category, ceiling} -> {category, StreamData.integer(2..ceiling)} end)
    |> StreamData.optional_map()
  end

  defp refused_limits do
    gen all(
          name <- StreamData.member_of([:expr_depth, :sql_length, :ctes]),
          value <- StreamData.one_of([StreamData.integer(-50..-1), StreamData.constant(2 ** 31)]),
          stray <- StreamData.member_of([5, {name, 5}, [{name, "5"}], [{"ctes", 5}]]),
          refused <-
            StreamData.member_of([
              {[{name, value}], :invalid_limit_value, %{category: name, value: value}},
              {[{name, 5}, {name, value}], :invalid_option,
               %{key: name, value: value, reason: :duplicate_key}},
              {stray, :invalid_option, %{key: :limits, value: stray, reason: :invalid_value}},
              {[name], :invalid_option, %{key: nil, value: name, reason: :not_a_pair}},
              {[expr_dept: 5], :invalid_limit_category, nil}
            ])
        ) do
      refused
    end
  end

  # From half of a maximum up: a connect runs SQL, which a far lower limit refuses.
  defp around_a_maximum(maximums) do
    gen all(
          {name, maximum} <- StreamData.member_of(maximums),
          value <-
            StreamData.one_of([
              StreamData.member_of([maximum, maximum + 1]),
              StreamData.integer(div(maximum, 2)..(2 * maximum))
            ])
        ) do
      {name, maximum, value}
    end
  end

  defp in_force_after(name, value) do
    {:ok, conn} = Xqlite.open_in_memory()
    {:ok, in_force} = Xqlite.put_limit(conn, name, value)
    :ok = XqliteNIF.close(conn)
    in_force
  end

  defp in_force(conn) do
    for {name, _} <- @defaults, {:ok, value} <- [Xqlite.get_limit(conn, name)], do: {name, value}
  end
end
