defmodule XqliteEcto3.FkDiagnosticsTest do
  @moduledoc """
  Rich FK diagnostics: the reactive replay must be deterministic and
  stable — repeated diagnoses of the same state produce identical
  output, violations arrive in a guaranteed sort order, concurrent
  writers cannot disturb a diagnosis, and every failure degrades to
  the original blind error.
  """

  use ExUnit.Case, async: true

  alias XqliteEcto3.Connection, as: Conn
  alias XqliteEcto3.Driver
  alias XqliteEcto3.Error
  alias XqliteEcto3.Error.{Constraint, FkViolation}

  # What a repo gets when it sets no :diagnostics_budget_ms of its own.
  @budget_ms 500

  # An allowance the replayed write outlives many times over, on a
  # fixture whose scans cost a fraction of it.
  @slow_write_allowance_ms 5

  # Longer than `settled_cancellers/1` waits below: a canceller nobody
  # told to stand down is still sitting on an allowance this size when
  # that helper gives up.
  @long_allowance_ms 60_000

  defp tmp_db(tag) do
    Path.join(
      System.tmp_dir!(),
      "xqlite_fk_diag_#{tag}_#{:erlang.unique_integer([:positive])}.db"
    )
  end

  defp start_conn(path, opts) do
    {:ok, pid} =
      DBConnection.start_link(
        XqliteEcto3.Driver,
        Keyword.merge(
          [database: path, pool_size: 1, show_sensitive_data_on_connection_error: true],
          opts
        )
      )

    pid
  end

  defp exec!(pid, sql, params \\ []) do
    {:ok, result} = Conn.query(pid, sql, params, [])
    result
  end

  defp exec(pid, sql, params \\ []) do
    Conn.query(pid, sql, params, [])
  end

  setup context do
    path = context.test |> Atom.to_string() |> String.replace(~r/[^A-Za-z0-9]/, "") |> tmp_db()

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
    end)

    pid = start_conn(path, rich_fk_diagnostics: true)

    exec!(pid, "CREATE TABLE p(id INTEGER PRIMARY KEY)")
    exec!(pid, "CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id))")

    {:ok, pid: pid, path: path}
  end

  test "a WITHOUT ROWID child's fresh violation is counted out of the baseline", %{pid: pid} do
    exec!(pid, "CREATE TABLE wr(k TEXT PRIMARY KEY, p_id INTEGER REFERENCES p(id)) WITHOUT ROWID")
    exec!(pid, "PRAGMA foreign_keys = 0")
    exec!(pid, "INSERT INTO wr(k, p_id) VALUES ('orphan', 999)")
    exec!(pid, "PRAGMA foreign_keys = 1")

    assert {:error, %Error{details: %Constraint{} = d}} =
             exec(pid, "INSERT INTO wr(k, p_id) VALUES ('victim', 998)")

    assert d.fk_diagnostics == :ok

    assert [%FkViolation{child_table: "wr", child_rowid: nil, fk_id: 0}] = d.fk_violations
  end

  test "a statement timeout past the reserve still diagnoses the violation", %{pid: pid} do
    assert {:error, %Error{details: %Constraint{} = d}} =
             Conn.query(pid, "INSERT INTO ch VALUES (1, 999)", [], timeout: 400)

    assert d.fk_diagnostics == :ok
    assert [%FkViolation{child_table: "ch", parent_table: "p", fk_id: 0}] = d.fk_violations
  end

  # 20 ms is the reserve the diagnosis leaves for the error path that
  # follows it, so a deadline no larger than that leaves nothing to spend.
  test "a statement timeout inside the reserve skips the diagnosis", %{pid: pid} do
    assert {:error, %Error{details: %Constraint{} = d}} =
             Conn.query(pid, "INSERT INTO ch VALUES (1, 999)", [], timeout: 20)

    assert {:unavailable, {:deadline_near, remaining_ms}} = d.fk_diagnostics
    assert is_integer(remaining_ms)
    assert d.fk_violations == []
  end

  test "a violation at a reused rowid is unavailable, not nothing", %{pid: pid} do
    exec!(pid, "PRAGMA foreign_keys = 0")
    exec!(pid, "INSERT INTO ch(id, p_id) VALUES (7, 999)")
    exec!(pid, "PRAGMA foreign_keys = 1")

    assert {:error, %Error{details: %Constraint{fk_diagnostics: diagnostics}}} =
             exec(pid, "INSERT OR REPLACE INTO ch(id, p_id) VALUES (7, 998)")

    assert diagnostics == {:unavailable, :masked_by_baseline}
  end

  test "a raw COMMIT's deferred violation is diagnosed in place", %{pid: pid} do
    exec!(pid, "BEGIN")
    exec!(pid, "PRAGMA defer_foreign_keys = 1")
    exec!(pid, "INSERT INTO ch(id, p_id) VALUES (1, 999)")

    assert {:error, %Error{details: %Constraint{} = details}} = exec(pid, "COMMIT")
    assert details.fk_diagnostics == :ok
    assert [%FkViolation{child_table: "ch", parent_table: "p"}] = details.fk_violations

    assert %{rows: [[1]]} = exec!(pid, "PRAGMA defer_foreign_keys")
    exec!(pid, "ROLLBACK")
  end

  test "execute-path violation is enriched with the exact FK details", %{pid: pid} do
    {:error, %Error{} = err} = exec(pid, "INSERT INTO ch VALUES (1, 999)")

    assert %Constraint{
             subtype: :constraint_foreign_key,
             fk_diagnostics: :ok,
             fk_violations: [
               %FkViolation{
                 child_table: "ch",
                 child_rowid: 1,
                 parent_table: "p",
                 child_columns: ["p_id"],
                 parent_columns: ["id"],
                 constraint_name: "ch_p_id_fkey"
               }
             ]
           } = err.details
  end

  test "a pre-existing orphan elsewhere is not blamed on the statement", %{pid: pid} do
    exec!(pid, "CREATE TABLE q(id INTEGER PRIMARY KEY)")
    exec!(pid, "CREATE TABLE al(id INTEGER PRIMARY KEY, q_id INTEGER REFERENCES q(id))")
    exec!(pid, "PRAGMA foreign_keys = 0")
    exec!(pid, "INSERT INTO al VALUES (7, 999)")
    exec!(pid, "PRAGMA foreign_keys = 1")

    {:error, %Error{details: %Constraint{} = d}} = exec(pid, "INSERT INTO ch VALUES (1, 999)")

    assert d.fk_diagnostics == :ok

    assert [%FkViolation{child_table: "ch", constraint_name: "ch_p_id_fkey"}] = d.fk_violations
  end

  test "violations past the cap are truncated with the total on the status", %{pid: pid} do
    handler_id = "fk-trunc-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler_id,
      [:xqlite_ecto3, :fk_diagnostics, :stop],
      fn _event, _measurements, metadata, _config -> send(parent, {:fk_stop, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    exec!(pid, "INSERT INTO p VALUES (1)")
    for i <- 1..30, do: exec!(pid, "INSERT INTO ch VALUES (#{i}, 1)")

    {:error, %Error{details: %Constraint{} = d}} = exec(pid, "DELETE FROM p WHERE id = 1")

    assert d.fk_diagnostics == {:truncated, 30}
    assert length(d.fk_violations) == 24

    assert_truncation_reported()
  end

  # The truncation holds in both builds; only the event announcing it
  # depends on the flag, so that assertion is what the flag chooses.
  if XqliteEcto3.Telemetry.enabled?() do
    defp assert_truncation_reported do
      assert_receive {:fk_stop, metadata}
      assert metadata.diagnostics_status == :truncated
      assert metadata.violations_count == 24
      assert metadata.violations_total == 30
    end
  else
    defp assert_truncation_reported do
      refute_received {:fk_stop, _metadata}
    end
  end

  test "repeated replay of the same violation is byte-identical", %{pid: pid} do
    results =
      for _ <- 1..10 do
        {:error, %Error{details: %Constraint{} = d}} = exec(pid, "INSERT INTO ch VALUES (1, 999)")
        {d.fk_diagnostics, d.fk_violations}
      end

    assert [{:ok, [%FkViolation{}]}] = Enum.uniq(results)
  end

  test "multiple violations in one statement arrive in sorted, stable order", %{pid: pid} do
    {:error, %Error{details: %Constraint{} = d}} =
      exec(pid, "INSERT INTO ch VALUES (3, 903), (1, 901), (2, 902)")

    assert d.fk_diagnostics == :ok
    assert Enum.map(d.fk_violations, & &1.child_rowid) == [1, 2, 3]
    assert Enum.map(d.fk_violations, & &1.constraint_name) |> Enum.uniq() == ["ch_p_id_fkey"]
  end

  test "two FKs on one table resolve to the violated one", %{pid: pid} do
    exec!(pid, "CREATE TABLE a(id INTEGER PRIMARY KEY)")
    exec!(pid, "CREATE TABLE b(id INTEGER PRIMARY KEY)")

    exec!(pid, """
    CREATE TABLE ch2(
      id INTEGER PRIMARY KEY,
      a_id INTEGER REFERENCES a(id),
      b_id INTEGER REFERENCES b(id)
    )
    """)

    exec!(pid, "INSERT INTO a VALUES (1)")

    {:error, %Error{details: %Constraint{} = d}} =
      exec(pid, "INSERT INTO ch2 VALUES (1, 1, 777)")

    assert d.fk_diagnostics == :ok

    assert [
             %FkViolation{
               child_table: "ch2",
               parent_table: "b",
               child_columns: ["b_id"],
               parent_columns: ["id"],
               constraint_name: "ch2_b_id_fkey"
             }
           ] = d.fk_violations
  end

  test "compound FK reports both columns and a joined name", %{pid: pid} do
    exec!(pid, "CREATE TABLE p2(x INTEGER, y INTEGER, PRIMARY KEY (x, y))")

    exec!(pid, """
    CREATE TABLE ch3(
      id INTEGER PRIMARY KEY,
      x1 INTEGER,
      y1 INTEGER,
      FOREIGN KEY (x1, y1) REFERENCES p2(x, y)
    )
    """)

    {:error, %Error{details: %Constraint{} = d}} =
      exec(pid, "INSERT INTO ch3 VALUES (1, 5, 6)")

    assert d.fk_diagnostics == :ok

    assert [
             %FkViolation{
               child_table: "ch3",
               parent_table: "p2",
               child_columns: ["x1", "y1"],
               parent_columns: ["x", "y"],
               constraint_name: "ch3_x1_y1_fkey"
             }
           ] = d.fk_violations
  end

  test "WITHOUT ROWID child table reports child_rowid as nil", %{pid: pid} do
    exec!(pid, """
    CREATE TABLE ch4(
      code TEXT PRIMARY KEY,
      p_id INTEGER REFERENCES p(id)
    ) WITHOUT ROWID
    """)

    {:error, %Error{details: %Constraint{} = d}} =
      exec(pid, "INSERT INTO ch4 VALUES ('k', 999)")

    assert d.fk_diagnostics == :ok
    assert [%FkViolation{child_table: "ch4", child_rowid: nil}] = d.fk_violations
  end

  test "flag off keeps today's blind error", %{path: path} do
    pid = start_conn(path <> ".off", rich_fk_diagnostics: false)

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ".off" <> ext)
    end)

    exec!(pid, "CREATE TABLE p(id INTEGER PRIMARY KEY)")
    exec!(pid, "CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id))")

    {:error, %Error{details: %Constraint{} = d}} = exec(pid, "INSERT INTO ch VALUES (1, 999)")

    assert d.subtype == :constraint_foreign_key
    assert d.fk_diagnostics == :not_run
    assert d.fk_violations == []
  end

  test "commit-time deferred violation is enriched without replay", %{pid: pid} do
    err =
      try do
        DBConnection.transaction(pid, fn conn ->
          {:ok, _} = Conn.query(conn, "PRAGMA defer_foreign_keys = ON", [], [])
          {:ok, _} = Conn.query(conn, "INSERT INTO ch VALUES (1, 999)", [], [])
          :will_fail_at_commit
        end)

        :no_error
      rescue
        e in Error -> e
      end

    assert %Error{details: %Constraint{} = d} = err
    assert d.subtype == :constraint_foreign_key
    assert d.fk_diagnostics == :ok

    assert [%FkViolation{child_table: "ch", child_rowid: 1, constraint_name: "ch_p_id_fkey"}] =
             d.fk_violations
  end

  test "inside a transaction the write lock excludes concurrent writers from the diagnosis",
       %{pid: pid, path: path} do
    # busy_timeout 0: a blocked writer fails immediately instead of
    # waiting out the default 5s.
    writer = start_conn(path, busy_timeout: 0)

    err =
      try do
        DBConnection.transaction(pid, fn conn ->
          # BEGIN IMMEDIATE (the driver's transaction mode) holds the
          # write lock: the concurrent writer cannot commit anything
          # between our failure and the replay.
          {:error, %Error{type: :database_busy}} =
            exec(writer, "INSERT INTO p VALUES (999)")

          case Conn.query(conn, "INSERT INTO ch VALUES (1, 999)", [], []) do
            {:error, e} -> DBConnection.rollback(conn, e)
            other -> other
          end
        end)
      rescue
        e in Error -> {:raised, e}
      end

    assert {:error, %Error{details: %Constraint{} = d}} = err
    assert d.fk_diagnostics == :ok

    assert [%FkViolation{child_table: "ch", parent_table: "p", constraint_name: "ch_p_id_fkey"}] =
             d.fk_violations
  end

  test "violation fixed before the replay yields :ok with no violations", %{pid: pid} do
    # Outside a transaction there is a window between the original
    # failure and the replay; if a concurrent writer fixes the
    # violation in that window, the replay honestly reports that the
    # violation is no longer reproducible — never an invented one.
    # Staged deterministically by diagnosing a statement that does not
    # violate at replay time.
    exec!(pid, "INSERT INTO p VALUES (42)")

    reason = {:constraint_violation, %{kind: :constraint_foreign_key, message: "FK failed"}}

    {:ok, raw} = XqliteNIF.open(db_path(pid))
    on_exit(fn -> XqliteNIF.close(raw) end)
    {:ok, _} = XqliteNIF.set_pragma(raw, "foreign_keys", true)

    enriched =
      XqliteEcto3.FkDiagnostics.wrap_with_replay(
        reason,
        raw,
        "INSERT INTO ch VALUES (7, 42)",
        [],
        @budget_ms
      )

    assert %Error{details: %Constraint{fk_diagnostics: :ok, fk_violations: []}} = enriched
  end

  defp db_path(pid) do
    {:ok, %{rows: [[_seq, _name, path] | _]}} = Conn.query(pid, "PRAGMA database_list", [], [])
    path
  end

  test "diagnostics failure degrades to the original blind error" do
    path = tmp_db("degrade")

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
    end)

    {:ok, conn} = XqliteNIF.open(path)
    :ok = XqliteNIF.close(conn)

    reason = {:constraint_violation, %{kind: :constraint_foreign_key, message: "FK failed"}}

    err =
      XqliteEcto3.FkDiagnostics.wrap_with_replay(
        reason,
        conn,
        "INSERT INTO x VALUES (1)",
        [],
        @budget_ms
      )

    assert %Error{details: %Constraint{} = d} = err
    assert d.subtype == :constraint_foreign_key
    assert {:unavailable, _structured_reason} = d.fk_diagnostics
    assert d.fk_violations == []
    # The original error is intact.
    assert err.type == :constraint_violation
    assert err.message == "FK failed"
  end

  test "defer_foreign_keys is reset after a diagnosis inside an open transaction",
       %{pid: pid} do
    err =
      try do
        DBConnection.transaction(pid, fn conn ->
          case Conn.query(conn, "INSERT INTO ch VALUES (1, 999)", [], []) do
            {:error, e} -> DBConnection.rollback(conn, e)
            other -> other
          end
        end)
      rescue
        e in Error -> {:raised, e}
      end

    assert {:error, %Error{details: %Constraint{fk_diagnostics: :ok}}} = err

    # If the replay leaked defer_foreign_keys = ON, this immediate
    # violation would NOT fire (enforcement deferred to commit).
    {:error, %Error{details: %Constraint{subtype: :constraint_foreign_key}}} =
      exec(pid, "INSERT INTO ch VALUES (2, 998)")
  end

  # Not compiled into the no-op build: no span fires there.
  if XqliteEcto3.Telemetry.enabled?() do
    test "fk_diagnostics telemetry span fires with violations_count", %{pid: pid} do
      handler_id = "fk-diag-#{:erlang.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach_many(
        handler_id,
        [[:xqlite_ecto3, :fk_diagnostics, :start], [:xqlite_ecto3, :fk_diagnostics, :stop]],
        fn name, measurements, metadata, _ ->
          send(test_pid, {:telemetry_event, name, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:error, _} = exec(pid, "INSERT INTO ch VALUES (1, 999)")

      assert_receive {:telemetry_event, [:xqlite_ecto3, :fk_diagnostics, :start], _,
                      %{mode: :replay, conn: conn}}

      assert_receive {:telemetry_event, [:xqlite_ecto3, :fk_diagnostics, :stop], measurements,
                      metadata}

      assert is_integer(measurements.duration)
      assert metadata.violations_count == 1
      assert metadata.diagnostics_status == :ok

      # :stop keeps everything :start announced — a handler that binds :mode or
      # :conn must survive this event, not be detached by :telemetry for raising.
      assert metadata.mode == :replay
      assert metadata.conn == conn
    end
  end

  # The token the replay's reads run under is created inside the
  # diagnosis and never leaves it, so handing one in is the only way to
  # ask those reads whether they still carry it.
  describe "the cancel token the replay's reads carry" do
    setup do
      {:ok, conn: fk_conn("replay_token")}
    end

    test "a token already cancelled stops the replay at its first read", %{conn: conn} do
      {:ok, token} = XqliteNIF.create_cancel_token()
      :ok = XqliteNIF.cancel_operation(token)

      replayed = replay_orphan(conn, cancel_token: token)

      assert %Constraint{
               fk_diagnostics: {:unavailable, :operation_cancelled},
               fk_violations: []
             } = replayed.details
    end

    test "with no token handed in the same replay reports the violation", %{conn: conn} do
      replayed = replay_orphan(conn, [])

      assert %Constraint{fk_diagnostics: :ok, fk_violations: [%FkViolation{child_table: "ch"}]} =
               replayed.details
    end
  end

  # The replayed write is the caller's own statement run again under
  # deferred enforcement, and it takes no cancel token: cancelling it
  # would cancel a write inside the caller's transaction. A thousand
  # child rows make the scans around it cost a fraction of the
  # allowance, so the write is what spends it — and the clock check
  # after the write is then the only thing that can report an overrun.
  # A token on the write would cut it short and name the cancel instead.
  describe "the replayed write" do
    setup do
      conn = fk_conn("replay_write")

      {:ok, _} =
        XqliteNIF.query(
          conn,
          "INSERT INTO ch(id, p_id) SELECT x + 1000000, 1 FROM (WITH RECURSIVE c(x) AS " <>
            "(SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 1000) SELECT x FROM c)",
          []
        )

      {:ok, conn: conn}
    end

    test "outliving the allowance costs the diagnosis, not the transaction", %{conn: conn} do
      {:ok, _} = XqliteNIF.query(conn, "BEGIN", [])
      {:ok, _} = XqliteNIF.query(conn, "INSERT INTO p(id) VALUES (2)", [])

      replayed =
        XqliteEcto3.FkDiagnostics.wrap_with_replay(
          {:constraint_violation,
           %{kind: :constraint_foreign_key, message: "FOREIGN KEY constraint failed"}},
          conn,
          "INSERT INTO ch(id, p_id, b) VALUES (8, 999, zeroblob(40000000))",
          [],
          @slow_write_allowance_ms
        )

      assert %Constraint{fk_diagnostics: {:unavailable, {:diagnostics_budget_exceeded, _spent}}} =
               replayed.details

      assert {:ok, true} = XqliteNIF.transaction_status(conn)

      assert {:ok, %{rows: [[1]]}} =
               XqliteNIF.query(conn, "SELECT count(*) FROM p WHERE id = 2", [])
    end
  end

  test "a diagnosis leaves no canceller waiting behind it" do
    path = tmp_db("canceller")

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
    end)

    pid = start_conn(path, rich_fk_diagnostics: true, diagnostics_budget_ms: @long_allowance_ms)
    exec!(pid, "CREATE TABLE p(id INTEGER PRIMARY KEY)")
    exec!(pid, "CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id))")
    exec!(pid, "INSERT INTO p(id) VALUES (1)")

    before = cancellers()

    assert {:error, %Error{details: %Constraint{fk_diagnostics: :ok}}} =
             exec(pid, "INSERT INTO ch VALUES (1, 999)")

    assert settled_cancellers(before) == []
  end

  defp fk_conn(tag) do
    path = tmp_db(tag)

    on_exit(fn ->
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
    end)

    {:ok, conn} = XqliteNIF.open(path)
    on_exit(fn -> XqliteNIF.close(conn) end)

    # Durability is not what these two pin, and the replayed write is
    # large enough to sit on a slow disk for as long as it sits on the
    # allowance.
    {:ok, _} = XqliteNIF.set_pragma(conn, "foreign_keys", true)
    {:ok, _} = XqliteNIF.set_pragma(conn, "journal_mode", :memory)
    {:ok, _} = XqliteNIF.set_pragma(conn, "synchronous", :off)
    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE p(id INTEGER PRIMARY KEY)", [])

    {:ok, _} =
      XqliteNIF.query(
        conn,
        "CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id), b BLOB)",
        []
      )

    {:ok, _} = XqliteNIF.query(conn, "INSERT INTO p(id) VALUES (1)", [])

    conn
  end

  defp replay_orphan(conn, opts) do
    XqliteEcto3.FkDiagnostics.wrap_with_replay(
      {:constraint_violation,
       %{kind: :constraint_foreign_key, message: "FOREIGN KEY constraint failed"}},
      conn,
      "INSERT INTO ch(id, p_id) VALUES (7, 999)",
      [],
      @budget_ms,
      :infinity,
      opts
    )
  end

  defp cancellers do
    Enum.filter(Process.list(), fn pid ->
      match?(
        {:current_function, {XqliteEcto3.Cancellation, _, _}},
        Process.info(pid, :current_function)
      )
    end)
  end

  # Wide on purpose: what is under test is that the process goes away at
  # all, not how soon the scheduler gets to it.
  defp settled_cancellers(before) do
    Enum.reduce_while(1..100, [], fn _attempt, _acc ->
      case Enum.reject(cancellers(), fn pid -> pid in before end) do
        [] -> {:halt, []}
        still_waiting -> wait_once(still_waiting)
      end
    end)
  end

  defp wait_once(still_waiting) do
    Process.sleep(20)
    {:cont, still_waiting}
  end

  describe "a diagnosis that ends the transaction" do
    setup do
      path = tmp_db("replay_rollback")

      {:ok, state} =
        Driver.connect(
          database: path,
          journal_mode: :memory,
          busy_timeout: 1_000,
          rich_fk_diagnostics: true
        )

      on_exit(fn ->
        Driver.disconnect(:normal, state)
        for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
      end)

      {:ok, state: state}
    end

    # The replay's middle step is the caller's own write run again under
    # deferred enforcement, and a write SQLite answers by rolling back
    # takes the caller's transaction with it. The verdict the error path
    # took before the diagnosis is stale by then: read it again, or the
    # transaction body carries on in autocommit and commits durably
    # inside a transaction that reports failure.
    test "a replay whose write rolls the transaction back disconnects", %{state: state} do
      state = run!(state, "CREATE TABLE p(id INTEGER PRIMARY KEY)")

      state =
        run!(
          state,
          "CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id), b BLOB)"
        )

      state = run!(state, "INSERT INTO p(id) VALUES (1)")
      {state, %{rows: [[pages]]}} = run(state, "PRAGMA page_count")

      # A page ceiling two pages above the file: the violating statement
      # never writes a page (SQLite refuses it before the insert), while
      # the replay, with enforcement deferred, writes the row and runs
      # out of pages.
      state = run!(state, "PRAGMA max_page_count = #{pages + 2}")

      {:ok, nil, state} = Driver.handle_begin([], state)
      state = run!(state, "INSERT INTO p(id) VALUES (2)")

      violating = %XqliteEcto3.Query{
        statement: "INSERT INTO ch(id, p_id, b) VALUES (1, 999, zeroblob(4000000))"
      }

      assert {:disconnect, %Error{type: :constraint_violation, details: details}, _state} =
               Driver.handle_execute(violating, [], [], state)

      assert %Constraint{subtype: :constraint_foreign_key} = details
      assert {:ok, false} = XqliteNIF.transaction_status(state.conn)
    end

    defp run(state, sql) do
      {:ok, _query, result, state} =
        Driver.handle_execute(%XqliteEcto3.Query{statement: sql}, [], [], state)

      {state, result}
    end

    defp run!(state, sql) do
      {state, _result} = run(state, sql)
      state
    end
  end
end
