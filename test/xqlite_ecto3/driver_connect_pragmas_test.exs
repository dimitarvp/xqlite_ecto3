defmodule XqliteEcto3.DriverConnectPragmasTest do
  use ExUnit.Case, async: true

  import XqliteEcto3.DriverHelper, only: [connect!: 1]

  alias XqliteEcto3.Driver
  alias XqliteEcto3.URL
  alias XqliteNIF, as: NIF

  defp tmp_db!(kind) do
    path =
      Path.join(System.tmp_dir!(), "xq_pragmas_#{kind}_#{:erlang.unique_integer([:positive])}.db")

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm", "-journal"], do: File.rm(path <> ext)
    end)

    path
  end

  defp pragma!(conn, name) do
    assert {:ok, value} = NIF.get_pragma(conn, name)
    value
  end

  describe "config-optional pragmas" do
    test "auto_vacuum, wal_autocheckpoint, and mmap_size apply when given" do
      state =
        connect!(
          database: tmp_db!("opts"),
          auto_vacuum: :full,
          wal_autocheckpoint: 250,
          mmap_size: 68_719_476_736
        )

      assert pragma!(state.conn, "auto_vacuum") == 1
      assert pragma!(state.conn, "wal_autocheckpoint") == 250
      assert pragma!(state.conn, "mmap_size") == 68_719_476_736
    end

    test "absent optional pragmas leave SQLite defaults untouched" do
      state = connect!(database: tmp_db!("defaults"))

      assert pragma!(state.conn, "auto_vacuum") == 0
      assert pragma!(state.conn, "wal_autocheckpoint") == 1000
      assert pragma!(state.conn, "mmap_size") == 0
    end
  end

  describe "previously hardcoded pragmas" do
    test "cache_size and foreign_keys honor explicit config" do
      state =
        connect!(database: tmp_db!("explicit"), cache_size: -2_000, foreign_keys: false)

      assert pragma!(state.conn, "cache_size") == -2_000
      assert pragma!(state.conn, "foreign_keys") == 0
    end

    test "cache_size and foreign_keys keep the adapter defaults when absent" do
      state = connect!(database: tmp_db!("adapter_defaults"))

      assert pragma!(state.conn, "cache_size") == -64_000
      assert pragma!(state.conn, "foreign_keys") == 1
    end
  end

  describe "diagnostics budget" do
    test "the connection carries the configured allowance" do
      state = connect!(database: tmp_db!("budget_set"), diagnostics_budget_ms: 25)

      assert state.diagnostics_budget_ms == 25
    end

    test "an unset allowance is half a second" do
      state = connect!(database: tmp_db!("budget_default"))

      assert state.diagnostics_budget_ms == 500
    end

    test "a zero allowance is accepted and turns the diagnoses off" do
      state = connect!(database: tmp_db!("budget_zero"), diagnostics_budget_ms: 0)

      assert state.diagnostics_budget_ms == 0
    end
  end

  describe "busy_timeout validation" do
    test "the int32 boundaries connect and read back exactly" do
      zero = connect!(database: tmp_db!("busy_zero"), busy_timeout: 0)
      max = connect!(database: tmp_db!("busy_max"), busy_timeout: 2_147_483_647)

      assert pragma!(zero.conn, "busy_timeout") == 0
      assert pragma!(max.conn, "busy_timeout") == 2_147_483_647
    end

    test ":infinity connects and reads back as the most SQLite takes" do
      state = connect!(database: tmp_db!("busy_infinity"), busy_timeout: :infinity)

      assert pragma!(state.conn, "busy_timeout") == 2_147_483_647
    end

    test "out-of-range values and other non-integers are structured connect errors" do
      for bad <- [:forever, -1, 2_147_483_648, "3000", 1500.5] do
        assert {:error, %XqliteEcto3.Error{type: :invalid_busy_timeout}} =
                 Driver.connect(database: tmp_db!("busy_bad"), busy_timeout: bad)
      end
    end
  end

  describe "pragma-bound config validation" do
    # SQLite's pragma parser silently falls back to a default on any
    # unrecognized value (journal_mode: :walk means DELETE mode,
    # foreign_keys: :nonsense means enforcement OFF), so the adapter is
    # the only loud layer.
    test "invalid values are structured connect errors, never silent fallbacks" do
      rejections = [
        {:journal_mode, :walk, :invalid_journal_mode},
        {:journal_mode, "wal", :invalid_journal_mode},
        {:synchronous, :ful, :invalid_synchronous},
        {:synchronous, 2, :invalid_synchronous},
        {:temp_store, :mem, :invalid_temp_store},
        {:foreign_keys, :nonsense, :invalid_foreign_keys},
        {:foreign_keys, "true", :invalid_foreign_keys},
        {:trusted_schema, "true", :invalid_trusted_schema},
        {:cache_size, :lots, :invalid_cache_size},
        {:cache_size, 1.5, :invalid_cache_size},
        {:cache_size, 2_147_483_648, :invalid_cache_size},
        {:auto_vacuum, :ful, :invalid_auto_vacuum},
        {:wal_autocheckpoint, -1, :invalid_wal_autocheckpoint},
        {:wal_autocheckpoint, 2_147_483_648, :invalid_wal_autocheckpoint},
        {:mmap_size, 1.5, :invalid_mmap_size},
        {:mmap_size, 68_719_476_737, :invalid_mmap_size},
        {:rich_fk_diagnostics, "true", :invalid_rich_fk_diagnostics},
        {:rich_fk_diagnostics, 1, :invalid_rich_fk_diagnostics},
        {:diagnostics_budget_ms, -1, :invalid_diagnostics_budget_ms},
        {:diagnostics_budget_ms, 1.5, :invalid_diagnostics_budget_ms},
        {:diagnostics_budget_ms, "500", :invalid_diagnostics_budget_ms},
        {:diagnostics_budget_ms, :infinity, :invalid_diagnostics_budget_ms}
      ]

      for {key, bad, type} <- rejections do
        assert {:error, %XqliteEcto3.Error{type: ^type}} =
                 Driver.connect([{:database, tmp_db!("cfg_bad")}, {key, bad}])
      end
    end

    test "malformed hook options are structured connect errors, never raises" do
      name = :"hook_probe_#{System.os_time(:nanosecond)}"
      Process.register(self(), name)

      rejections = [
        {[progress: {name, [tag: "string_tag"]}], :invalid_hook_option},
        {[progress: {name, [tag: 7]}], :invalid_hook_option},
        {[progress: {name, [every_n: -1]}], :invalid_hook_option},
        {[progress: {name, [every_n: 4_294_967_296]}], :invalid_hook_option},
        {[progress: {name, [every_n: "x"]}], :invalid_hook_option},
        {[progress: {name, [every_n: nil]}], :invalid_hook_option},
        {[progress: {name, [every_n: 5, bogus: 1]}], :invalid_hook_option},
        {[progress: {name, [1, 2, 3]}], :invalid_hook_config}
      ]

      for {hooks, type} <- rejections do
        assert {:error, %XqliteEcto3.Error{type: ^type}} =
                 Driver.connect(database: tmp_db!("cfg_hooks"), hooks: hooks)
      end

      assert {:ok, _state} =
               Driver.connect(
                 database: tmp_db!("cfg_hooks_ok"),
                 hooks: [progress: {name, [every_n: 5, tag: :probe]}]
               )
    end

    test "concurrent connects on a fresh file survive the WAL conversion race" do
      for round <- 1..8 do
        db = tmp_db!("cfg_walrace_#{round}")

        results =
          1..2
          |> Enum.map(fn _ -> Task.async(fn -> Driver.connect(database: db) end) end)
          |> Task.await_many(30_000)

        assert Enum.all?(results, &match?({:ok, _}, &1))
      end
    end

    test "config-only enum values the URL parser does not offer still connect" do
      state =
        connect!(
          database: tmp_db!("cfg_persist"),
          journal_mode: :persist,
          auto_vacuum: :none,
          rich_fk_diagnostics: true
        )

      assert pragma!(state.conn, "journal_mode") == "persist"
      assert state.rich_fk_diagnostics == true
    end
  end

  describe "URL round-trip" do
    test "every pragma the URL parser accepts takes effect at connect" do
      # The URL string stays platform-neutral: Windows absolute paths
      # (C:\...) are not expressible in the sqlite:// grammar, so the
      # real tmp path is swapped into the parsed opts instead.
      url =
        "sqlite:///ignored.db?auto_vacuum=incremental&wal_autocheckpoint=0" <>
          "&mmap_size=2097152&cache_size=-2000&foreign_keys=false" <>
          "&journal_mode=truncate&synchronous=full&temp_store=file&busy_timeout=1234" <>
          "&trusted_schema=true"

      assert {:ok, parsed} = URL.parse(url)
      opts = Keyword.put(parsed, :database, tmp_db!("url"))
      state = connect!(opts)

      assert pragma!(state.conn, "auto_vacuum") == 2
      assert pragma!(state.conn, "wal_autocheckpoint") == 0
      assert pragma!(state.conn, "mmap_size") == 2_097_152
      assert pragma!(state.conn, "cache_size") == -2_000
      assert pragma!(state.conn, "foreign_keys") == 0
      assert pragma!(state.conn, "journal_mode") == "truncate"
      assert pragma!(state.conn, "synchronous") == 2
      assert pragma!(state.conn, "temp_store") == 1
      assert pragma!(state.conn, "busy_timeout") == 1234
      assert pragma!(state.conn, "trusted_schema") == 1
    end
  end

  describe "custom_pragmas" do
    test "apply after the defaults, so explicit config wins" do
      state =
        connect!(
          database: tmp_db!("custom"),
          custom_pragmas: [{:journal_mode, "truncate"}, {"cache_size", -2_000}]
        )

      assert pragma!(state.conn, "journal_mode") == "truncate"
      assert pragma!(state.conn, "cache_size") == -2_000
    end

    test "malformed entry is a structured connect error" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_custom_pragma}} =
               Driver.connect(database: tmp_db!("bad_entry"), custom_pragmas: [:oops])
    end

    test "non-list value is a structured connect error" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_custom_pragmas}} =
               Driver.connect(database: tmp_db!("bad_shape"), custom_pragmas: :nope)
    end

    test "an invalid pragma name surfaces the NIF's structured error" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_pragma_name}} =
               Driver.connect(database: tmp_db!("bad_name"), custom_pragmas: [{"no;pe", 1}])
    end
  end

  describe "trusted_schema" do
    defmodule Repo, do: use(Ecto.Repo, otp_app: :xqlite_ecto3, adapter: XqliteEcto3)

    test "a connection has the value given and is off without it, read-only ones too" do
      path = tmp_db!("trusted_schema")
      :ok = XqliteEcto3.storage_up(database: path)

      for mode <- [:readwrite, :readonly],
          {option, read_back} <- [
            {[], 0},
            {[trusted_schema: false], 0},
            {[trusted_schema: true], 1}
          ] do
        state = connect!([database: path, mode: mode] ++ option)
        assert {mode, option, pragma!(state.conn, "trusted_schema")} == {mode, option, read_back}
      end
    end

    test "a file whose CHECK calls a function SQLite refuses opens only with it on" do
      path = tmp_db!("trusted_check")
      {:ok, conn} = NIF.open(path)
      {:ok, _} = NIF.set_pragma(conn, "trusted_schema", true)

      :ok =
        NIF.execute_batch(conn, """
        CREATE VIRTUAL TABLE places USING rtree(id, low, high);
        CREATE TABLE visits (n INTEGER, CHECK (rtreecheck('places') = 'ok'));
        """)

      :ok = NIF.close(conn)

      assert {:error, %XqliteEcto3.Error{type: :cannot_execute_pragma, details: %{code: 11}}} =
               Driver.connect(database: path)

      start_supervised!({Repo, database: path, trusted_schema: true})
      assert %{num_rows: 1} = Repo.query!("INSERT INTO visits (n) VALUES (7)")
      assert %{rows: [[7]]} = Repo.query!("SELECT n FROM visits")
    end

    test "a stored view searches with MATCH only with it on" do
      path = tmp_db!("trusted_view")
      start_supervised!({Repo, database: path, trusted_schema: true})
      Repo.query!("CREATE VIRTUAL TABLE docs USING fts5(body)")
      Repo.query!("CREATE VIEW hits AS SELECT count(*) FROM docs WHERE docs MATCH 'beam'")
      assert %{rows: [[0]]} = Repo.query!("SELECT * FROM hits")
      :ok = stop_supervised(Repo)
      start_supervised!({Repo, database: path})
      refused = Repo.query("SELECT * FROM hits")
      assert {:error, %{type: :sqlite_failure, details: %{code: 1}}} = refused
    end
  end

  describe "mode: :readonly" do
    test "reads work, writes fail structurally, write-pragmas are skipped" do
      path = tmp_db!("ro")

      rw = connect!(database: path)
      {:ok, _} = NIF.execute(rw.conn, "CREATE TABLE t(x INTEGER)", [])
      {:ok, 1} = NIF.execute(rw.conn, "INSERT INTO t(x) VALUES (7)", [])
      :ok = NIF.close(rw.conn)

      # auto_vacuum given but silently skipped in readonly mode — the connect
      # must succeed rather than fail on a write-requiring pragma.
      state = connect!(database: path, mode: :readonly, auto_vacuum: :full)

      assert {:ok, %{rows: [[7]]}} = NIF.query(state.conn, "SELECT x FROM t", [])

      assert {:error, {:read_only_database, %{}}} =
               NIF.execute(state.conn, "INSERT INTO t(x) VALUES (8)", [])

      assert pragma!(state.conn, "journal_mode") == "wal"
    end

    test "invalid mode is a structured connect error" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_connection_mode}} =
               Driver.connect(database: tmp_db!("badmode"), mode: :turbo)
    end

    test "a transaction mode in the connection :mode slot gets its own refusal" do
      for txn_mode <- [:transaction, :savepoint, :deferred, :immediate, :exclusive] do
        assert {:error, %XqliteEcto3.Error{type: :transaction_mode_as_connection_mode}} =
                 Driver.connect(database: tmp_db!("txnmode"), mode: txn_mode)
      end
    end
  end

  describe "connect failure surface" do
    test "a missing parent directory yields the structured open error carrying the path" do
      bad_path = "/nonexistent_xq_dir_#{:erlang.unique_integer([:positive])}/db.sqlite"

      assert {:error,
              %XqliteEcto3.Error{
                type: :cannot_open_database,
                details: %{path: ^bad_path, code: code}
              }} = Driver.connect(database: bad_path)

      assert is_integer(code)
    end
  end

  # PRAGMA foreign_keys is per-connection and off by default in SQLite, so
  # enforcement must be re-established on every connection the driver hands
  # out. A pool replaces a dropped connection by calling disconnect/2 then
  # connect/1 — this exercises exactly that pair and proves the replacement
  # connection still rejects foreign-key violations.
  describe "foreign key enforcement survives a disconnect/reconnect cycle" do
    test "the reconnected connection still rejects FK violations structurally" do
      db = tmp_db!("fk_reconnect")

      first = connect!(database: db)
      :ok = create_fk_schema(first.conn)

      assert %XqliteEcto3.Error{
               type: :constraint_violation,
               details: %XqliteEcto3.Error.Constraint{subtype: :constraint_foreign_key}
             } = insert_orphan(first.conn, 1)

      assert pragma!(first.conn, "foreign_keys") == 1

      :ok = Driver.disconnect(%DBConnection.ConnectionError{message: "forced"}, first)

      second = connect!(database: db)

      assert pragma!(second.conn, "foreign_keys") == 1

      # A foreign-key error (not a missing-table error) proves both that the
      # schema persisted on the file and that enforcement is live again.
      assert %XqliteEcto3.Error{
               type: :constraint_violation,
               details: %XqliteEcto3.Error.Constraint{subtype: :constraint_foreign_key}
             } = insert_orphan(second.conn, 2)
    end
  end

  defp create_fk_schema(conn) do
    {:ok, _} = NIF.query_with_changes(conn, "CREATE TABLE parents (id INTEGER PRIMARY KEY)", [])

    {:ok, _} =
      NIF.query_with_changes(
        conn,
        "CREATE TABLE children (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parents(id))",
        []
      )

    :ok
  end

  defp insert_orphan(conn, id) do
    {:error, reason} =
      NIF.query_with_changes(conn, "INSERT INTO children (id, parent_id) VALUES (#{id}, 999)", [])

    XqliteEcto3.Error.wrap(reason)
  end
end
