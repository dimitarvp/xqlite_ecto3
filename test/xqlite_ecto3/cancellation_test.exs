defmodule XqliteEcto3.CancellationTest do
  use ExUnit.Case, async: true

  alias XqliteEcto3.Driver
  alias XqliteNIF, as: NIF

  setup do
    db_path =
      Path.join(
        System.tmp_dir!(),
        "xqlite_ecto3_cancel_#{:erlang.unique_integer([:positive])}.db"
      )

    {:ok, state} =
      Driver.connect(
        database: db_path,
        journal_mode: :memory,
        busy_timeout: 1_000
      )

    slow_sql = """
    WITH RECURSIVE cnt(x) AS (
      SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 10000000
    )
    SELECT COUNT(*) FROM cnt
    """

    on_exit(fn -> File.rm(db_path) end)

    {:ok, state: state, slow_sql: slow_sql}
  end

  describe ":timeout in opts is honored" do
    test "sub-second timeout cancels a long-running query", %{state: state, slow_sql: sql} do
      query = %XqliteEcto3.Query{statement: sql, ref: make_ref()}
      started = System.monotonic_time(:millisecond)
      result = Driver.handle_execute(query, [], [timeout: 100], state)
      elapsed = System.monotonic_time(:millisecond) - started

      assert {:error, %DBConnection.ConnectionError{message: "query timed out"}, _} = result
      assert elapsed < 2_000, "cancellation took #{elapsed}ms, expected under 2s"
    end

    @tag capture_log: true
    test "a negative timeout cancels at once instead of running unbounded",
         %{state: state, slow_sql: sql} do
      query = %XqliteEcto3.Query{statement: sql, ref: make_ref()}
      started = System.monotonic_time(:millisecond)
      result = Driver.handle_execute(query, [], [timeout: -1], state)
      elapsed = System.monotonic_time(:millisecond) - started

      assert {:error, %DBConnection.ConnectionError{}, _} = result
      assert elapsed < 1_000, "a negative timeout ran for #{elapsed}ms"
    end

    test "fast query with short timeout still completes", %{state: state} do
      query = %XqliteEcto3.Query{statement: "SELECT 1", ref: make_ref()}

      assert {:ok, _query, result, _state} =
               Driver.handle_execute(query, [], [timeout: 100], state)

      assert result.rows == [[1]]
    end

    test ":infinity timeout runs without a deadline", %{state: state} do
      query = %XqliteEcto3.Query{statement: "SELECT 1", ref: make_ref()}

      assert {:ok, _query, result, _state} =
               Driver.handle_execute(query, [], [timeout: :infinity], state)

      assert result.rows == [[1]]
    end

    test "default 15s timeout is applied when :timeout absent", %{state: state} do
      query = %XqliteEcto3.Query{statement: "SELECT 1", ref: make_ref()}
      assert {:ok, _query, result, _state} = Driver.handle_execute(query, [], [], state)
      assert result.rows == [[1]]
    end

    test "cancel does not leak cancel_query messages into mailbox", %{state: state, slow_sql: sql} do
      receive do
        _ -> :drained
      after
        0 -> :ok
      end

      query = %XqliteEcto3.Query{statement: sql, ref: make_ref()}
      {:error, _, _} = Driver.handle_execute(query, [], [timeout: 50], state)

      refute_received {:cancel_query, _}
    end
  end

  describe "post-cancel connection state" do
    defp exec(state, sql, timeout) do
      query = %XqliteEcto3.Query{statement: sql, ref: make_ref()}
      Driver.handle_execute(query, [], [timeout: timeout], state)
    end

    test "connection is reusable after a cached-path timeout", %{state: state, slow_sql: sql} do
      {:error, %DBConnection.ConnectionError{}, state} = exec(state, sql, 100)

      # A fresh token is created per operation, so the spent one cannot bleed
      # into the next op — a generous-timeout query must complete, not cancel.
      assert {:ok, _q, %{rows: [[1]]}, state} = exec(state, "SELECT 1", 5_000)
      # The cached slow statement is reset after cancel and remains usable.
      assert {:error, %DBConnection.ConnectionError{}, state} = exec(state, sql, 100)
      assert {:ok, _q, %{rows: [[7]]}, _state} = exec(state, "SELECT 7", 5_000)
    end

    test "connection is reusable after a one-shot-path timeout", %{slow_sql: sql} do
      db =
        Path.join(
          System.tmp_dir!(),
          "xqlite_ecto3_cancel_os_#{:erlang.unique_integer([:positive])}.db"
        )

      on_exit(fn -> File.rm(db) end)

      {:ok, state} =
        Driver.connect(database: db, journal_mode: :memory, statement_cache_size: 0)

      {:error, %DBConnection.ConnectionError{}, state} = exec(state, sql, 100)
      assert {:ok, _q, %{rows: [[1]]}, _state} = exec(state, "SELECT 1", 5_000)
    end

    test "timeout inside a transaction leaves it open and rollback-able", %{
      state: state,
      slow_sql: sql
    } do
      {:ok, nil, state} = Driver.handle_begin([], state)
      {:error, %DBConnection.ConnectionError{}, state} = exec(state, sql, 100)

      # Cancellation aborts the statement but not the surrounding transaction.
      assert NIF.txn_state(state.conn, "main") == {:ok, :write}
      assert state.transaction_status == :transaction

      assert {:ok, nil, state} = Driver.handle_rollback([], state)
      assert {:ok, _q, %{rows: [[1]]}, _state} = exec(state, "SELECT 1", 5_000)
    end

    test "rollback after an in-transaction timeout undoes the write", %{
      state: state,
      slow_sql: sql
    } do
      {:ok, _, _, state} =
        exec(state, "CREATE TABLE cancel_txn(id INTEGER PRIMARY KEY, v INTEGER)", 5_000)

      {:ok, _, _, state} = exec(state, "INSERT INTO cancel_txn(id, v) VALUES (1, 100)", 5_000)
      {:ok, nil, state} = Driver.handle_begin([], state)
      {:ok, _, _, state} = exec(state, "UPDATE cancel_txn SET v = 999 WHERE id = 1", 5_000)

      {:error, %DBConnection.ConnectionError{}, state} = exec(state, sql, 100)
      {:ok, nil, state} = Driver.handle_rollback([], state)

      assert {:ok, _q, %{rows: [[100]]}, _state} =
               exec(state, "SELECT v FROM cancel_txn WHERE id = 1", 5_000)
    end
  end

  describe "timeout through a real DBConnection pool" do
    setup do
      db =
        Path.join(
          System.tmp_dir!(),
          "xqlite_ecto3_cancel_pool_#{:erlang.unique_integer([:positive])}.db"
        )

      {:ok, pool} =
        DBConnection.start_link(Driver,
          database: db,
          pool_size: 1,
          journal_mode: :memory,
          busy_timeout: 1_000
        )

      on_exit(fn -> File.rm(db) end)
      {:ok, pool: pool}
    end

    defp pool_exec(pool, sql, opts) do
      DBConnection.prepare_execute(
        pool,
        %XqliteEcto3.Query{statement: sql, ref: make_ref()},
        [],
        opts
      )
    end

    # The pool applies its own checkout deadline from the same :timeout, so a
    # timed-out query surfaces a structured ConnectionError promptly and the pool
    # keeps serving. (DBConnection recycles the connection at the deadline — as
    # with any DBConnection adapter — which the direct-driver tests above cannot
    # observe; this pins the pool-level contract, not connection identity.)
    @tag capture_log: true
    test "cancels promptly with a structured error and the pool keeps serving", %{
      pool: pool,
      slow_sql: sql
    } do
      started = System.monotonic_time(:millisecond)
      result = pool_exec(pool, sql, timeout: 100)
      elapsed = System.monotonic_time(:millisecond) - started

      assert {:error, %DBConnection.ConnectionError{}} = result

      assert elapsed < 2_000,
             "pooled timeout took #{elapsed}ms; uncancelled the query runs ~3500ms"

      # Self-heals: a subsequent query on the same pool succeeds.
      assert {:ok, _q, %{rows: [[1]]}} = pool_exec(pool, "SELECT 1", timeout: 5_000)
    end

    # Two different failures wear the same exception and are told apart by
    # `reason`: a query the deadline cancelled reports `:error`, while a
    # caller that never got a connection because every one of them was busy
    # reports `:queue_timeout`. Nothing here measures elapsed time.
    @tag capture_log: true
    test "a cancelled query reports reason :error", %{pool: pool, slow_sql: sql} do
      assert {:error, %DBConnection.ConnectionError{reason: :error}} =
               pool_exec(pool, sql, timeout: 100)
    end

    # DBConnection's checkout deadline is armed before the caller queues,
    # the driver's own cancel timer only once the connection is in hand.
    # Hold the single connection long enough and the deadline is already
    # spent when the victim finally checks out, so the pool disconnects
    # the connection under the victim's first call. Whichever of the two
    # fires, the caller sees DBConnection's own error — never an adapter
    # error about a connection somebody else closed.
    @tag capture_log: true
    test "a victim whose deadline expired while queueing still reports DBConnection's error",
         %{slow_sql: sql} do
      for _run <- 1..10 do
        assert {:error, %DBConnection.ConnectionError{}} = forced_holder_win(sql)
      end
    end

    defp forced_holder_win(sql) do
      db =
        Path.join(
          System.tmp_dir!(),
          "xqlite_ecto3_cancel_holder_#{:erlang.unique_integer([:positive])}.db"
        )

      # A queue that never gives up on a waiting caller, so the victim
      # always reaches a connection and the outcome is the race this test
      # is about, not a caller dropped before it got there.
      {:ok, pool} =
        DBConnection.start_link(Driver,
          database: db,
          pool_size: 1,
          journal_mode: :memory,
          busy_timeout: 1_000,
          queue_target: 5_000,
          queue_interval: 5_000
        )

      parent = self()

      holder =
        spawn(fn ->
          DBConnection.run(
            pool,
            fn _conn ->
              send(parent, :holding)
              Process.sleep(400)
            end,
            timeout: :infinity
          )
        end)

      assert_receive :holding, 5_000
      Process.sleep(20)

      result = pool_exec(pool, sql, timeout: 100)

      Process.exit(holder, :kill)
      GenServer.stop(pool, :normal, 5_000)
      File.rm(db)

      result
    end

    @tag capture_log: true
    test "a caller that cannot get a connection reports reason :queue_timeout" do
      db =
        Path.join(
          System.tmp_dir!(),
          "xqlite_ecto3_cancel_queue_#{:erlang.unique_integer([:positive])}.db"
        )

      # One connection, and a queue that gives up on a waiting caller at once,
      # so the wait below never depends on how fast the machine is.
      {:ok, pool} =
        DBConnection.start_link(Driver,
          database: db,
          pool_size: 1,
          queue_target: 1,
          queue_interval: 1,
          journal_mode: :memory
        )

      on_exit(fn -> File.rm(db) end)

      # The 1 ms queue drops ANY caller that arrives while the pool's async
      # connect is still in flight — including the warm-up and the holder
      # below on a slow machine. Retry both until the pool actually serves:
      # the assertion of interest is only the VICTIM's error shape, which is
      # guaranteed once the holder holds.
      warmed_up? =
        Enum.any?(1..200, fn _attempt ->
          case pool_exec(pool, "SELECT 1", timeout: 5_000) do
            {:ok, _query, _result} -> true
            {:error, _not_ready_yet} -> Process.sleep(25) == :ok and false
          end
        end)

      assert warmed_up?

      parent = self()

      spawn(fn ->
        Enum.reduce_while(1..200, :not_holding, fn _attempt, _acc ->
          try do
            DBConnection.run(
              pool,
              fn _conn ->
                send(parent, :holding)
                Process.sleep(3_000)
              end,
              timeout: :infinity
            )

            {:halt, :held}
          catch
            _kind, _dropped_from_queue ->
              Process.sleep(25)
              {:cont, :not_holding}
          end
        end)
      end)

      assert_receive :holding, 10_000

      # The caller never reaches SQLite, so this is not a cancelled query and
      # does not report the cancel's :error reason.
      assert {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} =
               pool_exec(pool, "SELECT 1", timeout: 100)
    end
  end

  if XqliteEcto3.Telemetry.enabled?() do
    alias Ecto.Integration.PoolRepo

    describe "a client killed while its call runs without a deadline" do
      @endless_sql """
      WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt)
      SELECT count(*) FROM cnt
      """

      for {call, cache_size} <- [cached_query: 50, uncached_query: 0, stream: 50] do
        @tag capture_log: true
        test "#{call}: the call stops and the pool of one serves the next client" do
          pool =
            start_supervised!(
              {PoolRepo,
               name: nil,
               pool_size: 1,
               statement_cache_size: unquote(cache_size),
               queue_target: 5_000,
               queue_interval: 5_000}
            )

          PoolRepo.put_dynamic_repo(pool)
          conn = XqliteEcto3.with_xqlite(pool, &report_progress_here/1)

          handler_id = "killed-client-#{:erlang.unique_integer([:positive])}"
          event = [:xqlite_ecto3, :disconnect]
          :ok = :telemetry.attach(handler_id, event, &__MODULE__.forward_disconnect/4, self())
          on_exit(fn -> :telemetry.detach(handler_id) end)

          {:ok, client} =
            Task.start(fn ->
              PoolRepo.put_dynamic_repo(pool)
              run_endless(unquote(call))
            end)

          assert_receive {:xqlite_progress, _count, _elapsed_ms}, 10_000
          Process.exit(client, :kill)

          assert {:ok, %{rows: [[1]]}} = PoolRepo.query("SELECT 1")
          assert_receive {:disconnected, ^conn}, 10_000
        end
      end

      defp report_progress_here(conn) do
        {:ok, _handle} = Xqlite.register_progress_hook(conn, self(), every_n: 100_000)
        conn
      end

      defp run_endless(:stream) do
        PoolRepo.transaction(
          fn ->
            PoolRepo.get_dynamic_repo()
            |> Ecto.Adapters.SQL.stream(@endless_sql, [], timeout: :infinity)
            |> Stream.run()
          end,
          timeout: :infinity
        )
      end

      defp run_endless(_query), do: PoolRepo.query!(@endless_sql, [], timeout: :infinity)
    end

    @doc false
    def forward_disconnect(_event, _measurements, %{conn: conn}, test_pid) do
      send(test_pid, {:disconnected, conn})
    end
  end

  describe "direct NIF cancellation" do
    test "NIF supports cancel tokens and reports :operation_cancelled", %{
      state: state,
      slow_sql: sql
    } do
      {:ok, token} = NIF.create_cancel_token()
      parent = self()

      spawn_link(fn ->
        Process.sleep(30)
        :ok = NIF.cancel_operation(token)
        send(parent, :cancelled)
      end)

      result = NIF.query_with_changes_cancellable(state.conn, sql, [], [token])
      assert result == {:error, :operation_cancelled}
      assert_received :cancelled
    end
  end
end
