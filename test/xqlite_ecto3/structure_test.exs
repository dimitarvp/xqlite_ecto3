defmodule XqliteEcto3.StructureTest do
  use ExUnit.Case, async: true

  @tmp_dir System.tmp_dir!()
  @sqlite3_available System.find_executable("sqlite3") != nil

  defp unique_path(prefix) do
    Path.join(@tmp_dir, "#{prefix}_#{:erlang.unique_integer([:positive])}")
  end

  # ---------------------------------------------------------------------------
  # structure_dump (requires sqlite3 CLI)
  # ---------------------------------------------------------------------------

  if @sqlite3_available do
    test "structure_dump creates SQL dump file" do
      db = unique_path("struct_dump") <> ".db"
      dump_path = unique_path("struct_dump") <> ".sql"

      on_exit(fn ->
        File.rm(db)
        File.rm(dump_path)
      end)

      {:ok, conn} = XqliteNIF.open(db)
      XqliteNIF.execute(conn, "CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT)")
      XqliteNIF.execute(conn, "INSERT INTO things VALUES (1, 'hello')")
      XqliteNIF.close(conn)

      config = [database: db, dump_path: dump_path]
      assert {:ok, ^dump_path} = XqliteEcto3.structure_dump("priv", config)
      assert File.exists?(dump_path)

      content = File.read!(dump_path)
      assert content =~ "CREATE TABLE"
      assert content =~ "things"
    end

    test "structure_dump creates parent directories" do
      db = unique_path("struct_dump_dir") <> ".db"
      nested_dir = unique_path("struct_dump_nested")
      dump_path = Path.join(nested_dir, "structure.sql")

      on_exit(fn ->
        File.rm(db)
        File.rm_rf(nested_dir)
      end)

      {:ok, conn} = XqliteNIF.open(db)
      XqliteNIF.execute(conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
      XqliteNIF.close(conn)

      config = [database: db, dump_path: dump_path]
      assert {:ok, ^dump_path} = XqliteEcto3.structure_dump("priv", config)
      assert File.exists?(dump_path)
    end

    test "structure_dump follows trusted_schema of the configuration" do
      db = unique_path("struct_dump_trusted") <> ".db"
      dump_path = unique_path("struct_dump_trusted") <> ".sql"
      on_exit(fn -> Enum.each([db, dump_path], &File.rm/1) end)
      create = "CREATE TABLE visits (n, CHECK (rtreecheck('places') = 'ok'))"
      config = [database: db, dump_path: dump_path]

      {:ok, conn} = XqliteNIF.open(db)
      {:ok, _} = XqliteNIF.set_pragma(conn, "trusted_schema", true)
      :ok = XqliteNIF.execute_batch(conn, create)
      :ok = XqliteNIF.close(conn)

      assert {:ok, ^dump_path} =
               XqliteEcto3.structure_dump("priv", [trusted_schema: true] ++ config)

      assert File.read!(dump_path) =~ create

      assert {:error, {:invalid_trusted_schema, {:trusted_schema, "true"}}} =
               XqliteEcto3.structure_dump("priv", [trusted_schema: "true"] ++ config)
    end
  end

  # ---------------------------------------------------------------------------
  # structure_load
  # ---------------------------------------------------------------------------

  test "structure_load creates tables from SQL file" do
    db_target = unique_path("struct_tgt") <> ".db"
    dump_path = unique_path("struct_load") <> ".sql"

    on_exit(fn ->
      File.rm(db_target)
      File.rm(dump_path)
    end)

    sql = """
    CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, label TEXT);
    INSERT INTO items VALUES (1, 'one');
    INSERT INTO items VALUES (2, 'two');
    """

    File.write!(dump_path, sql)

    config = [database: db_target, dump_path: dump_path]
    assert {:ok, ^dump_path} = XqliteEcto3.structure_load("priv", config)

    {:ok, conn} = XqliteNIF.open(db_target)

    {:ok, result} =
      XqliteNIF.query(
        conn,
        "SELECT name FROM sqlite_master WHERE type='table' AND name='items'",
        []
      )

    assert result.rows == [["items"]]

    {:ok, count} = XqliteNIF.query(conn, "SELECT count(*) FROM items", [])
    assert count.rows == [[2]]

    XqliteNIF.close(conn)
  end

  test "structure_load returns error for missing dump file" do
    db = unique_path("struct_nofile") <> ".db"
    dump_path = unique_path("struct_nofile") <> ".sql"

    config = [database: db, dump_path: dump_path]
    assert {:error, msg} = XqliteEcto3.structure_load("priv", config)
    assert msg == "Could not read #{dump_path}: :enoent"
  end

  test "structure_load reports a database it cannot open as a tuple" do
    dump_path = unique_path("struct_load_baddb") <> ".sql"
    db = Path.join([unique_path("struct_load_baddb"), "no", "such", "dir", "db.sqlite3"])

    on_exit(fn -> File.rm(dump_path) end)
    File.write!(dump_path, "CREATE TABLE loaded (id INTEGER);")

    assert {:error, {:cannot_open_database, %{path: ^db}}} =
             XqliteEcto3.structure_load("priv", database: db, dump_path: dump_path)
  end

  test "structure_load runs under the limits of the configuration" do
    dump_path = unique_path("struct_load_limits") <> ".sql"
    db = unique_path("struct_load_limits") <> ".db"
    on_exit(fn -> Enum.each([dump_path, db], &File.rm/1) end)
    check = Enum.map_join(1..300, " OR ", &"x = #{&1}")
    File.write!(dump_path, "CREATE TABLE deep (x INTEGER, CHECK (#{check}));")
    config = [database: db, dump_path: dump_path]

    assert {:error, _reason} = XqliteEcto3.structure_load("priv", config)

    assert {:error, {:invalid_limit_category, :expr_dept}} =
             XqliteEcto3.structure_load("priv", [limits: [expr_dept: 400]] ++ config)

    assert {:error, {:invalid_limit_value, %{value: 5_000, in_force: 1_000}}} =
             XqliteEcto3.structure_load("priv", [limits: [expr_depth: 5_000]] ++ config)

    assert {:ok, ^dump_path} =
             XqliteEcto3.structure_load("priv", [limits: [expr_depth: 400]] ++ config)
  end

  test "structure_load follows trusted_schema of the configuration" do
    dump_path = unique_path("struct_load_trusted") <> ".sql"
    db = unique_path("struct_load_trusted") <> ".db"
    on_exit(fn -> Enum.each([dump_path, db], &File.rm/1) end)
    File.write!(dump_path, "CREATE TABLE visits (n, CHECK (rtreecheck('places') = 'ok'));")
    config = [database: db, dump_path: dump_path]

    assert {:error, _reason} = XqliteEcto3.structure_load("priv", config)

    assert {:error, {:invalid_trusted_schema, {:trusted_schema, "true"}}} =
             XqliteEcto3.structure_load("priv", [trusted_schema: "true"] ++ config)

    assert {:ok, ^dump_path} =
             XqliteEcto3.structure_load("priv", [trusted_schema: true] ++ config)
  end

  test "structure_load waits for another connection's write lock" do
    db = unique_path("struct_load_locked") <> ".db"
    dump_path = unique_path("struct_load_locked") <> ".sql"

    on_exit(fn ->
      File.rm(db)
      File.rm(dump_path)
    end)

    File.write!(dump_path, "CREATE TABLE first (id);\nCREATE TABLE second (id);\n")
    {:ok, control} = XqliteNIF.open(db)
    test_pid = self()

    spawn(fn ->
      {:ok, _} = XqliteNIF.query(control, "BEGIN EXCLUSIVE", [])
      send(test_pid, :locked)
      Process.sleep(60)
      {:ok, _} = XqliteNIF.query(control, "COMMIT", [])
    end)

    assert_receive :locked, 5_000

    assert {:ok, ^dump_path} =
             XqliteEcto3.structure_load("priv", database: db, dump_path: dump_path)

    tables = "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name"
    assert {:ok, %{rows: [["first"], ["second"]]}} = XqliteNIF.query(control, tables, [])
    XqliteNIF.close(control)
  end

  # ---------------------------------------------------------------------------
  # structure_dump keeps its tuple contract whatever the machine has installed
  # ---------------------------------------------------------------------------

  test "structure_dump reports a missing sqlite3 executable as a tuple" do
    db = unique_path("struct_dump_exe") <> ".db"
    dump_path = unique_path("struct_dump_exe") <> ".sql"

    on_exit(fn ->
      File.rm(db)
      File.rm(dump_path)
    end)

    {:ok, conn} = XqliteNIF.open(db)
    XqliteNIF.close(conn)

    result = XqliteEcto3.structure_dump("priv", database: db, dump_path: dump_path)

    case System.find_executable("sqlite3") do
      nil -> assert {:error, {:missing_executable, "sqlite3"}} = result
      _exe -> assert {:ok, ^dump_path} = result
    end
  end

  test "structure_dump reports an unwritable dump path as a tuple" do
    db = unique_path("struct_dump_unwritable") <> ".db"
    blocker = unique_path("struct_dump_blocker")
    dump_path = Path.join(blocker, "structure.sql")

    on_exit(fn ->
      File.rm(db)
      File.rm(blocker)
    end)

    {:ok, conn} = XqliteNIF.open(db)
    XqliteNIF.close(conn)
    File.write!(blocker, "not a directory")

    assert {:error, {:cannot_write_dump, %{path: ^dump_path, reason: reason}}} =
             XqliteEcto3.structure_dump("priv", database: db, dump_path: dump_path)

    # File.mkdir_p/1 names a file in the way :enotdir on Elixir 1.19+ and
    # :eexist before that.
    assert reason in [:enotdir, :eexist]
  end

  # ---------------------------------------------------------------------------
  # Round-trip: dump then load (requires sqlite3 CLI)
  # ---------------------------------------------------------------------------

  if @sqlite3_available do
    test "structure_dump then structure_load round-trips schema" do
      db_source = unique_path("struct_rt_src") <> ".db"
      db_target = unique_path("struct_rt_tgt") <> ".db"
      dump_path = unique_path("struct_rt") <> ".sql"

      on_exit(fn ->
        File.rm(db_source)
        File.rm(db_target)
        File.rm(dump_path)
      end)

      {:ok, conn} = XqliteNIF.open(db_source)
      XqliteNIF.execute(conn, "CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
      XqliteNIF.close(conn)

      {:ok, _} = XqliteEcto3.structure_dump("priv", database: db_source, dump_path: dump_path)
      {:ok, _} = XqliteEcto3.structure_load("priv", database: db_target, dump_path: dump_path)

      {:ok, conn2} = XqliteNIF.open(db_target)

      {:ok, result} =
        XqliteNIF.query(
          conn2,
          "SELECT name FROM sqlite_master WHERE type='table' AND name='widgets'",
          []
        )

      assert result.rows == [["widgets"]]
      XqliteNIF.close(conn2)
    end
  end
end
