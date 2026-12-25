defmodule XqliteEcto3.ObservabilityTest do
  use ExUnit.Case, async: true

  import XqliteEcto3.DriverHelper, only: [connect!: 1]

  alias XqliteEcto3.Driver
  alias XqliteNIF, as: NIF

  defmodule ObsRepo do
    use Ecto.Repo, otp_app: :xqlite_ecto3_obs_test, adapter: XqliteEcto3
  end

  describe "repo-level txn_state and connection_stats" do
    setup do
      start_supervised!({ObsRepo, database: ":memory:", pool_size: 1})
      :ok
    end

    test "txn_state on an idle plain pool reports :none" do
      assert {:ok, :none} = XqliteEcto3.txn_state(ObsRepo)
    end

    test "txn_state on a name that is no database, and on the empty name, answers its error" do
      assert {:error, {:no_such_database, "nope"}} = XqliteEcto3.txn_state(ObsRepo, "nope")
      assert {:error, {:invalid_db_name, ""}} = XqliteEcto3.txn_state(ObsRepo, "")
    end

    test "connection_stats returns integer counters and the pending-violation flag" do
      assert {:ok, stats} = XqliteEcto3.connection_stats(ObsRepo)
      {deferred_fks?, counters} = Map.pop!(stats, :deferred_fks?)
      assert deferred_fks? == false
      assert map_size(counters) > 0
      assert Enum.all?(counters, fn {_k, v} -> is_integer(v) end)
    end
  end

  describe "connect-time hook subscribers" do
    test "config-registered update hook delivers messages from the connection" do
      Process.register(self(), :xq_obs_update_listener)

      state = connect!(hooks: [update: :xq_obs_update_listener])
      {:ok, 0} = NIF.execute(state.conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)", [])
      {:ok, 1} = NIF.execute(state.conn, "INSERT INTO t VALUES (7)", [])

      assert_receive {:xqlite_update, %{action: :insert, db_name: "main", table: "t", rowid: 7}}
    end

    @tag :tmp_dir
    test "a message holds the tag its entry gives, and nil where it gives none", ctx do
      Process.register(self(), :xq_obs_tag_listener)
      kinds = [:update, :wal, :commit, :rollback]

      hooks =
        Enum.map(kinds, &{&1, :xq_obs_tag_listener}) ++
          Enum.map(kinds, &{&1, {:xq_obs_tag_listener, tag: :writer}})

      state = connect!(database: Path.join(ctx.tmp_dir, "tags.db"), hooks: hooks)

      for sql <- ["CREATE TABLE t (x)", "BEGIN", "INSERT INTO t VALUES (7)", "ROLLBACK"],
          do: {:ok, _} = NIF.execute(state.conn, sql, [])

      for kind <- [:xqlite_update, :xqlite_wal, :xqlite_commit, :xqlite_rollback],
          tag <- [nil, :writer],
          do: assert_receive({^kind, %{tag: ^tag}})
    end

    test "progress hook accepts every_n and a tag and delivers ticks" do
      Process.register(self(), :xq_obs_progress_listener)

      state = connect!(hooks: [progress: {:xq_obs_progress_listener, every_n: 1, tag: :ticks}])

      {:ok, _} =
        NIF.query(
          state.conn,
          "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 200) " <>
            "SELECT count(*) FROM c",
          []
        )

      assert_receive {:xqlite_progress, %{tag: :ticks, ticks: ticks}} when is_integer(ticks)
    end

    test "unregistered subscriber name is a structured connect error" do
      assert {:error, %XqliteEcto3.Error{type: :hook_subscriber_not_registered}} =
               Driver.connect(database: ":memory:", hooks: [update: :xq_obs_no_such_proc])
    end

    test "unknown hook kind is a structured connect error" do
      Process.register(self(), :xq_obs_bad_kind_listener)

      assert {:error, %XqliteEcto3.Error{type: :invalid_hook_config}} =
               Driver.connect(
                 database: ":memory:",
                 hooks: [frobnicate: :xq_obs_bad_kind_listener]
               )
    end

    test "hooks config reaches connections opened through a repo" do
      Process.register(self(), :xq_obs_repo_listener)

      start_supervised!(
        {ObsRepo, database: ":memory:", pool_size: 1, hooks: [update: :xq_obs_repo_listener]}
      )

      ObsRepo.query!("CREATE TABLE t (id INTEGER PRIMARY KEY)")
      ObsRepo.query!("INSERT INTO t VALUES (42)")

      assert_receive {:xqlite_update, %{action: :insert, db_name: "main", table: "t", rowid: 42}}
    end
  end
end

defmodule XqliteEcto3.ObservabilitySandboxTest do
  use XqliteEcto3.AdapterCase, async: true

  test "under Sandbox, txn_state observes the sandboxed connection" do
    assert {:ok, :write} = XqliteEcto3.txn_state(Repo)
  end
end
