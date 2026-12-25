defmodule XqliteEcto3.UniqueIndexNamesTest do
  @moduledoc """
  A UNIQUE violation on a plain or partial unique index tells SQLite
  only which table and columns collided, never which index. The
  adapter reads the real index names back from the database on the
  error path, so a changeset can declare the name the index was
  actually created with.
  """

  use XqliteEcto3.AdapterCase, async: true

  import Ecto.Changeset

  alias XqliteEcto3.Connection, as: Conn
  alias XqliteEcto3.Error
  alias XqliteEcto3.Error.Constraint

  # What a repo gets when it sets no :diagnostics_budget_ms of its own.
  @budget_ms 500

  # Small enough that a mutant inflating the elapsed-time arithmetic
  # spends it, wide enough that three uncontended pragma reads never do.
  @small_budget_ms 10

  # What the lookup leaves of the statement's own deadline for the error
  # path that follows it.
  @reserve_ms 20

  defmodule Item do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_items" do
      field(:v, :string)
      field(:w, :string)
      field(:sku, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v, :w, :sku])
  end

  defmodule Part do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_parts" do
      field(:v, :string)
      field(:active, :integer)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v, :active])
  end

  defmodule Dupe do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_dupes" do
      field(:v, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v])
  end

  defmodule Sib do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_sibs" do
      field(:v, :string)
      field(:active, :integer)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v, :active])
  end

  defmodule Coll do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_colls" do
      field(:v, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v])
  end

  defmodule Auto do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_autos" do
      field(:v, :string)
      field(:active, :integer)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v, :active])
  end

  defmodule AutoColl do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_autocolls" do
      field(:v, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v])
  end

  defmodule Expr do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_exprs" do
      field(:v, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:v])
  end

  defmodule Pair do
    use Ecto.Schema

    import Ecto.Changeset

    schema "uix_pairs" do
      field(:a, :string)
      field(:b, :string)
    end

    def changeset(struct, attrs), do: cast(struct, attrs, [:a, :b])
  end

  setup_all do
    create_table!(
      "uix_items",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, w TEXT, sku TEXT, UNIQUE(sku)",
      [
        "CREATE UNIQUE INDEX IF NOT EXISTS items_v_unique ON uix_items(v)",
        "CREATE UNIQUE INDEX IF NOT EXISTS uix_items_w_index ON uix_items(w)"
      ]
    )

    create_table!(
      "uix_parts",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, active INTEGER",
      ["CREATE UNIQUE INDEX IF NOT EXISTS live_part_unique ON uix_parts(v) WHERE active = 1"]
    )

    create_table!(
      "uix_dupes",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT",
      [
        "CREATE UNIQUE INDEX IF NOT EXISTS dupe_left_unique ON uix_dupes(v)",
        "CREATE UNIQUE INDEX IF NOT EXISTS dupe_right_unique ON uix_dupes(v)"
      ]
    )

    create_table!(
      "uix_exprs",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT",
      ["CREATE UNIQUE INDEX IF NOT EXISTS expr_lower_unique ON uix_exprs(lower(v))"]
    )

    create_table!(
      "uix_pairs",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, a TEXT, b TEXT",
      ["CREATE UNIQUE INDEX IF NOT EXISTS pair_unique ON uix_pairs(b, a)"]
    )

    create_table!(
      "uix_sibs",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, active INTEGER",
      [
        "CREATE UNIQUE INDEX IF NOT EXISTS uix_sibs_v_index ON uix_sibs(v)",
        "CREATE UNIQUE INDEX IF NOT EXISTS sib_live ON uix_sibs(v) WHERE active = 1"
      ]
    )

    create_table!(
      "uix_colls",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT",
      [
        "CREATE UNIQUE INDEX IF NOT EXISTS uix_colls_v_index ON uix_colls(v)",
        "CREATE UNIQUE INDEX IF NOT EXISTS coll_nocase ON uix_colls(v COLLATE NOCASE)"
      ]
    )

    create_table!(
      "uix_autos",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, active INTEGER, UNIQUE(v)",
      ["CREATE UNIQUE INDEX IF NOT EXISTS auto_live ON uix_autos(v) WHERE active = 1"]
    )

    create_table!(
      "uix_autocolls",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, UNIQUE(v)",
      ["CREATE UNIQUE INDEX IF NOT EXISTS autocoll_nocase ON uix_autocolls(v COLLATE NOCASE)"]
    )

    create_table!(
      "uix_mixes",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, w TEXT",
      [
        "CREATE UNIQUE INDEX IF NOT EXISTS mix_lower_v ON uix_mixes(lower(v))",
        "CREATE UNIQUE INDEX IF NOT EXISTS mix_w_unique ON uix_mixes(w)"
      ]
    )

    # A column name carrying a dot is what makes SQLite's violation
    # message hold one separator more than the columns it names.
    create_table!("uix_dots", "id INTEGER PRIMARY KEY AUTOINCREMENT, \"a.b\" TEXT UNIQUE")

    create_table!("uix_shadows", "id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT UNIQUE")

    cap_columns = Enum.map_join(0..24, ", ", fn i -> "c#{i} TEXT" end)

    create_table!(
      "uix_caps",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, " <> cap_columns,
      for(i <- 0..24, do: "CREATE UNIQUE INDEX IF NOT EXISTS cap_uq_#{i} ON uix_caps(c#{i})")
    )
  end

  setup do
    clear_tables!([
      "uix_items",
      "uix_parts",
      "uix_dupes",
      "uix_exprs",
      "uix_pairs",
      "uix_sibs",
      "uix_colls",
      "uix_autos",
      "uix_autocolls",
      "uix_mixes",
      "uix_caps",
      "uix_dots",
      "uix_shadows"
    ])
  end

  # ---------------------------------------------------------------------------
  # Custom-named indexes
  # ---------------------------------------------------------------------------

  test "a custom-named unique index converts under its declared name" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{v: "dup"}))

    result =
      %Item{}
      |> Item.changeset(%{v: "dup"})
      |> unique_constraint(:v, name: "items_v_unique")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:v]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "items_v_unique"
  end

  test "a custom-named unique index is the only mapped constraint" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{v: "shape"}))

    assert {:error, %Error{} = err} = Repo.query("INSERT INTO uix_items(v) VALUES ('shape')", [])

    assert %Constraint{
             subtype: :constraint_unique,
             table: "uix_items",
             columns: ["v"],
             unique_index_names: ["items_v_unique"],
             unique_index_lookup: :ok
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "items_v_unique"]
  end

  test "a custom-named partial unique index converts under its declared name" do
    {:ok, _} = Repo.insert(Part.changeset(%Part{}, %{v: "dup", active: 1}))

    result =
      %Part{}
      |> Part.changeset(%{v: "dup", active: 1})
      |> unique_constraint(:v, name: "live_part_unique")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:v]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "live_part_unique"
  end

  test "a partial unique index only fires for rows its condition covers" do
    {:ok, _} = Repo.insert(Part.changeset(%Part{}, %{v: "dup", active: 1}))
    assert {:ok, _} = Repo.insert(Part.changeset(%Part{}, %{v: "dup", active: 0}))
  end

  test "a custom-named index over several columns matches in index order" do
    {:ok, _} = Repo.insert(Pair.changeset(%Pair{}, %{a: "a1", b: "b1"}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_pairs(a, b) VALUES ('a1', 'b1')", [])

    assert %Constraint{columns: ["b", "a"], unique_index_names: ["pair_unique"]} = err.details

    result =
      %Pair{}
      |> Pair.changeset(%{a: "a1", b: "b1"})
      |> unique_constraint(:a, name: "pair_unique")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:a]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "pair_unique"
  end

  # ---------------------------------------------------------------------------
  # Several unique indexes over the same columns
  # ---------------------------------------------------------------------------

  test "ambiguous candidates are recorded but the derived name is emitted" do
    {:ok, _} = Repo.insert(Dupe.changeset(%Dupe{}, %{v: "both"}))

    assert {:error, %Error{} = err} = Repo.query("INSERT INTO uix_dupes(v) VALUES ('both')", [])

    assert %Constraint{unique_index_names: ["dupe_left_unique", "dupe_right_unique"]} =
             err.details

    assert Conn.to_constraints(err, []) == [unique: "uix_dupes_v_index"]
  end

  test "a bare unique_constraint converts when the candidates are ambiguous" do
    {:ok, _} = Repo.insert(Dupe.changeset(%Dupe{}, %{v: "both"}))

    result =
      %Dupe{}
      |> Dupe.changeset(%{v: "both"})
      |> unique_constraint(:v)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert [{:v, {_msg, opts}}] = changeset.errors
    assert opts[:constraint_name] == "uix_dupes_v_index"
  end

  test "a sibling partial index does not break a by-the-book changeset" do
    {:ok, _} = Repo.insert(Sib.changeset(%Sib{}, %{v: "p", active: 0}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_sibs(v, active) VALUES ('p', 0)", [])

    assert %Constraint{unique_index_names: ["sib_live", "uix_sibs_v_index"]} = err.details
    assert Conn.to_constraints(err, []) == [unique: "uix_sibs_v_index"]

    result =
      %Sib{}
      |> Sib.changeset(%{v: "p", active: 0})
      |> unique_constraint(:v)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert [{:v, {_msg, opts}}] = changeset.errors
    assert opts[:constraint_name] == "uix_sibs_v_index"
  end

  test "a sibling index under another collation does not break a by-the-book changeset" do
    {:ok, _} = Repo.insert(Coll.changeset(%Coll{}, %{v: "c"}))

    assert {:error, %Error{} = err} = Repo.query("INSERT INTO uix_colls(v) VALUES ('c')", [])

    assert %Constraint{unique_index_names: ["coll_nocase", "uix_colls_v_index"]} = err.details
    assert Conn.to_constraints(err, []) == [unique: "uix_colls_v_index"]

    result =
      %Coll{}
      |> Coll.changeset(%{v: "c"})
      |> unique_constraint(:v)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert [{:v, {_msg, opts}}] = changeset.errors
    assert opts[:constraint_name] == "uix_colls_v_index"
  end

  test "an autoindex firing beside an innocent named partial sibling stays ambiguous" do
    {:ok, _} = Repo.insert(Auto.changeset(%Auto{}, %{v: "p", active: 0}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_autos(v, active) VALUES ('p', 0)", [])

    assert %Constraint{unique_index_names: ["auto_live", "sqlite_autoindex_uix_autos_1"]} =
             err.details

    assert Conn.to_constraints(err, []) == [unique: "uix_autos_v_index"]

    result =
      %Auto{}
      |> Auto.changeset(%{v: "p", active: 0})
      |> unique_constraint(:v)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert [{:v, {_msg, opts}}] = changeset.errors
    assert opts[:constraint_name] == "uix_autos_v_index"
  end

  test "an autoindex firing beside a named collation sibling stays ambiguous" do
    {:ok, _} = Repo.insert(AutoColl.changeset(%AutoColl{}, %{v: "c"}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_autocolls(v) VALUES ('c')", [])

    assert %Constraint{
             unique_index_names: ["autocoll_nocase", "sqlite_autoindex_uix_autocolls_1"]
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "uix_autocolls_v_index"]

    result =
      %AutoColl{}
      |> AutoColl.changeset(%{v: "c"})
      |> unique_constraint(:v)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert [{:v, {_msg, opts}}] = changeset.errors
    assert opts[:constraint_name] == "uix_autocolls_v_index"
  end

  test "more named unique indexes than the lookup cap degrade to the derived name" do
    {:ok, _} = Repo.query("INSERT INTO uix_caps(c0) VALUES ('x')", [])

    assert {:error, %Error{} = err} = Repo.query("INSERT INTO uix_caps(c0) VALUES ('x')", [])

    assert %Constraint{
             unique_index_names: [],
             unique_index_lookup: {:unavailable, {:too_many_unique_indexes, 25}}
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "uix_caps_c0_index"]
  end

  # ---------------------------------------------------------------------------
  # Controls — the conventional derived name must keep working
  # ---------------------------------------------------------------------------

  test "a conventionally named unique index still converts without a :name" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{w: "dup"}))

    result =
      %Item{}
      |> Item.changeset(%{w: "dup"})
      |> unique_constraint(:w)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:w]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "uix_items_w_index"
  end

  test "a table-level UNIQUE clause still converts under the derived name" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{sku: "dup"}))

    result =
      %Item{}
      |> Item.changeset(%{sku: "dup"})
      |> unique_constraint(:sku)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:sku]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "uix_items_sku_index"
  end

  test "a table-level UNIQUE clause maps to exactly one constraint" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{sku: "shape"}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_items(sku) VALUES ('shape')", [])

    # The backing sqlite_autoindex_* is recorded as the matching index,
    # but no changeset can declare it, so the derived name is emitted.
    assert %Constraint{
             unique_index_names: ["sqlite_autoindex_uix_items_1"],
             unique_index_lookup: :ok
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "uix_items_sku_index"]
  end

  test "an expression unique index keeps converting under the name SQLite reports" do
    {:ok, _} = Repo.insert(Expr.changeset(%Expr{}, %{v: "DUP"}))

    result =
      %Expr{}
      |> Expr.changeset(%{v: "dup"})
      |> unique_constraint(:v, name: "expr_lower_unique")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:v]
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "expr_lower_unique"
  end

  test "an expression unique index recovers its table and its nameless column" do
    {:ok, _} = Repo.insert(Expr.changeset(%Expr{}, %{v: "SHAPE"}))

    assert {:error, %Error{} = err} = Repo.query("INSERT INTO uix_exprs(v) VALUES ('shape')", [])

    assert %Constraint{
             index_name: "expr_lower_unique",
             table: "uix_exprs",
             columns: [nil],
             unique_index_names: ["expr_lower_unique"],
             unique_index_lookup: :ok
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "expr_lower_unique"]
  end

  # ---------------------------------------------------------------------------
  # Lookup budget
  # ---------------------------------------------------------------------------

  test "elapsed time at or under the budget stays within it" do
    assert XqliteEcto3.UniqueIndexNames.within_budget?(1_000, 50, 1_050)
    assert XqliteEcto3.UniqueIndexNames.within_budget?(1_000, 50, 1_000)
    assert XqliteEcto3.UniqueIndexNames.within_budget?(1_000, 0, 1_000)
  end

  test "elapsed time over the budget is out" do
    refute XqliteEcto3.UniqueIndexNames.within_budget?(1_000, 50, 1_051)
  end

  test "a small positive allowance still resolves an uncontended lookup" do
    conn = open_conn("small_budget")

    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE sb_items (id INTEGER PRIMARY KEY, v TEXT)", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX sb_items_real ON sb_items (v)", [])

    resolved =
      XqliteEcto3.UniqueIndexNames.resolve(small_budget_error(), conn, @small_budget_ms)

    assert %Constraint{unique_index_lookup: :ok, unique_index_names: ["sb_items_real"]} =
             resolved.details
  end

  # ---------------------------------------------------------------------------
  # The statement's remaining deadline
  # ---------------------------------------------------------------------------

  test "a deadline inside the reserve skips the lookup" do
    conn = open_conn("deadline_near")

    resolved =
      XqliteEcto3.UniqueIndexNames.resolve(zero_budget_error(), conn, @budget_ms, 10)

    assert %Constraint{
             unique_index_names: [],
             unique_index_lookup: {:unavailable, {:deadline_near, 10}}
           } = resolved.details
  end

  test "a deadline exactly at the reserve skips the lookup" do
    conn = open_conn("deadline_edge")

    resolved =
      XqliteEcto3.UniqueIndexNames.resolve(zero_budget_error(), conn, @budget_ms, @reserve_ms)

    assert %Constraint{
             unique_index_names: [],
             unique_index_lookup: {:unavailable, {:deadline_near, @reserve_ms}}
           } = resolved.details
  end

  test "a deadline past the reserve runs the lookup" do
    conn = open_conn("deadline_far")

    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE zb_items (id INTEGER PRIMARY KEY, v TEXT)", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX zb_items_real ON zb_items (v)", [])

    resolved =
      XqliteEcto3.UniqueIndexNames.resolve(zero_budget_error(), conn, @budget_ms, @budget_ms)

    assert %Constraint{unique_index_lookup: :ok, unique_index_names: ["zb_items_real"]} =
             resolved.details
  end

  # The deadline, not the configured allowance, is what is left to spend
  # here: 100 ms of statement timeout minus the reserve.
  test "a deadline shorter than the configured allowance still runs the lookup" do
    conn = open_conn("deadline_short")

    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE zb_items (id INTEGER PRIMARY KEY, v TEXT)", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX zb_items_real ON zb_items (v)", [])

    resolved = XqliteEcto3.UniqueIndexNames.resolve(zero_budget_error(), conn, @budget_ms, 100)

    assert %Constraint{unique_index_lookup: :ok, unique_index_names: ["zb_items_real"]} =
             resolved.details
  end

  test "a statement timeout below the allowance still names the index" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{v: "deadline"}))

    assert {:error, %Error{} = err} =
             Repo.query("INSERT INTO uix_items(v) VALUES ('deadline')", [], timeout: 50)

    assert %Constraint{
             unique_index_names: ["items_v_unique"],
             unique_index_lookup: :ok
           } = err.details

    assert Conn.to_constraints(err, []) == [unique: "items_v_unique"]
  end

  test "a declared index name converts at a timeout below the allowance" do
    {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{v: "declared"}))

    for timeout <- [400, 200] do
      result =
        %Item{}
        |> Item.changeset(%{v: "declared"})
        |> unique_constraint(:v, name: "items_v_unique")
        |> Repo.insert(timeout: timeout)

      assert {:error, changeset} = result
      assert {_msg, opts} = changeset.errors[:v]
      assert opts[:constraint] == :unique
      assert opts[:constraint_name] == "items_v_unique"
    end
  end

  # ---------------------------------------------------------------------------
  # Another database's table of the same name
  # ---------------------------------------------------------------------------

  test "a same-named table in an attached database degrades on the ambiguity" do
    conn = open_conn("attached")

    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE shared (col TEXT)", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX main_shared_idx ON shared (col)", [])
    {:ok, _} = XqliteNIF.query(conn, "ATTACH DATABASE ':memory:' AS other", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE other.shared (col TEXT)", [])

    {:ok, _} =
      XqliteNIF.query(conn, "CREATE UNIQUE INDEX other.other_shared_idx ON shared (col)", [])

    resolved = XqliteEcto3.UniqueIndexNames.resolve(shared_error(), conn, @budget_ms)

    assert %Constraint{
             unique_index_names: [],
             unique_index_lookup: {:unavailable, {:ambiguous_database, db_names}}
           } = resolved.details

    assert Enum.sort(db_names) == ["main", "other"]
    assert Conn.to_constraints(resolved, []) == [unique: "shared_col_index"]
  end

  # ---------------------------------------------------------------------------
  # Degradation
  # ---------------------------------------------------------------------------

  test "an unusable connection degrades to the conventional derived name" do
    conn = closed_conn("degrade")

    resolved = XqliteEcto3.UniqueIndexNames.resolve(vanished_table_error(), conn, @budget_ms)

    assert %Constraint{
             subtype: :constraint_unique,
             unique_index_names: [],
             unique_index_lookup: {:unavailable, _reason}
           } = resolved.details

    assert resolved.message == "UNIQUE constraint failed: gone.v"
    assert Conn.to_constraints(resolved, []) == [unique: "gone_v_index"]
  end

  test "a table that no longer exists degrades to the conventional derived name" do
    conn = open_conn("vanished")

    resolved = XqliteEcto3.UniqueIndexNames.resolve(vanished_table_error(), conn, @budget_ms)

    assert %Constraint{unique_index_names: []} = resolved.details
    assert Conn.to_constraints(resolved, []) == [unique: "gone_v_index"]
  end

  test "a zero busy_timeout leaves the configured budget alone, across many candidates" do
    conn = open_conn("zero_budget")

    decoy_cols = Enum.map_join(0..11, ", ", fn i -> "d#{i} TEXT" end)

    {:ok, _} =
      XqliteNIF.query(
        conn,
        "CREATE TABLE zb_items (id INTEGER PRIMARY KEY, v TEXT, #{decoy_cols})",
        []
      )

    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX zb_items_real ON zb_items (v)", [])

    for i <- 0..11 do
      {:ok, _} =
        XqliteNIF.query(conn, "CREATE UNIQUE INDEX zb_items_d#{i}_uq ON zb_items (d#{i})", [])
    end

    {:ok, _} = XqliteNIF.set_pragma(conn, "busy_timeout", 0)

    for _ <- 1..30 do
      resolved = XqliteEcto3.UniqueIndexNames.resolve(zero_budget_error(), conn, @budget_ms)

      assert %Constraint{unique_index_lookup: :ok, unique_index_names: ["zb_items_real"]} =
               resolved.details
    end
  end

  # ---------------------------------------------------------------------------
  # Telemetry
  # ---------------------------------------------------------------------------

  # Not compiled into the no-op build: no event fires there, and the
  # handler below would then be an unused function the compile refuses.
  if XqliteEcto3.Telemetry.enabled?() do
    test "a lookup that runs reports a span carrying its candidates and its reads" do
      handler_id = "uix-span-#{:erlang.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach_many(
        handler_id,
        [
          [:xqlite_ecto3, :unique_index_names, :start],
          [:xqlite_ecto3, :unique_index_names, :stop]
        ],
        &__MODULE__.forward_lookup_span/4,
        %{pid: test_pid, table: "uix_items"}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, _} = Repo.insert(Item.changeset(%Item{}, %{v: "span"}))

      assert {:error, %Error{}} = Repo.query("INSERT INTO uix_items(v) VALUES ('span')", [])

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :start], _measurements,
                      start_metadata}

      assert start_metadata.table == "uix_items"
      assert start_metadata.columns == ["v"]
      assert start_metadata.conn != nil

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :stop], measurements,
                      metadata}

      assert is_integer(measurements.duration)
      # Three unique indexes live on the table (v, w, and the autoindex
      # behind UNIQUE(sku)), so the db_name read, one index_list read and
      # three index_info reads; only the one over the violated column is
      # a candidate.
      assert metadata.lookup_status == :ok
      assert metadata.candidate_count == 1
      assert metadata.index_reads == 5

      # :stop keeps everything :start announced, so a handler bound to the
      # table or the connection survives the closing event.
      assert metadata.conn == start_metadata.conn
      assert metadata.table == start_metadata.table
      assert metadata.columns == start_metadata.columns
    end

    test "an ambiguous lookup on the index-name form reports the table it resolved" do
      handler_id = "uix-span-mixed-#{:erlang.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:xqlite_ecto3, :unique_index_names, :stop],
        &__MODULE__.forward_lookup_span/4,
        %{pid: self(), table: "uix_mixes"}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, _} = Repo.query("INSERT INTO uix_mixes(v, w) VALUES ('Ann', 'a')", [])

      assert {:error, %Error{}} =
               Repo.query("INSERT INTO uix_mixes(v, w) VALUES ('ann', 'b')", [])

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :stop], _measurements,
                      metadata}

      # SQLite names the index it hit and nothing else, so the span's
      # start carries no table and no columns; the lookup reads both
      # back and the closing event carries what it found.
      assert metadata.table == "uix_mixes"
      assert metadata.columns == [nil]
      assert metadata.lookup_status == :ambiguous
      assert metadata.candidate_count == 2
    end

    # Each outcome the lookup can reach counts its pragma reads
    # differently, and a subscriber reading that number is how the cost
    # of the error path is watched. All three below come from an
    # ordinary violation, not from a hand-built error.
    test "a message that does not come apart is refused before any read" do
      attach_lookup_span("uix-dots", "uix_dots")

      {:ok, _} = Repo.query("INSERT INTO uix_dots(\"a.b\") VALUES ('x')", [])

      assert {:error, %Error{details: %Constraint{} = details}} =
               Repo.query("INSERT INTO uix_dots(\"a.b\") VALUES ('x')", [])

      assert {:unavailable, {:unparseable_violation_table, _message}} =
               details.unique_index_lookup

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :stop], _measurements,
                      metadata}

      assert metadata.lookup_status == :unavailable
      assert metadata.index_reads == 0
    end

    test "a db_name read that cannot name one database still counts as a read" do
      attach_lookup_span("uix-shadows", "uix_shadows")

      Repo.query!("CREATE TEMP TABLE uix_shadows (v TEXT)")
      {:ok, _} = Repo.query("INSERT INTO main.uix_shadows(v) VALUES ('x')", [])

      assert {:error, %Error{details: %Constraint{} = details}} =
               Repo.query("INSERT INTO main.uix_shadows(v) VALUES ('x')", [])

      assert {:unavailable, {:ambiguous_database, db_names}} = details.unique_index_lookup
      assert Enum.sort(db_names) == ["main", "temp"]

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :stop], _measurements,
                      metadata}

      assert metadata.lookup_status == :unavailable
      assert metadata.index_reads == 1
    end

    test "past the cap the tally is the reads the lookup had already made" do
      attach_lookup_span("uix-caps", "uix_caps")

      {:ok, _} = Repo.query("INSERT INTO uix_caps(c0) VALUES ('x')", [])

      assert {:error, %Error{details: %Constraint{} = details}} =
               Repo.query("INSERT INTO uix_caps(c0) VALUES ('x')", [])

      assert {:unavailable, {:too_many_unique_indexes, 25}} = details.unique_index_lookup

      assert_receive {:lookup_span, [:xqlite_ecto3, :unique_index_names, :stop], _measurements,
                      metadata}

      assert metadata.lookup_status == :unavailable
      assert metadata.index_reads == 2
    end

    defp attach_lookup_span(tag, table) do
      handler_id = "#{tag}-#{:erlang.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:xqlite_ecto3, :unique_index_names, :stop],
        &__MODULE__.forward_lookup_span/4,
        %{pid: self(), table: table}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    @doc false
    def forward_lookup_span(
          name,
          measurements,
          %{table: table} = metadata,
          %{table: table} = config
        ) do
      send(config.pid, {:lookup_span, name, measurements, metadata})
    end

    def forward_lookup_span(_name, _measurements, _metadata, _config), do: :ok
  end

  defp zero_budget_error do
    Error.wrap(
      {:constraint_violation,
       %{
         kind: :constraint_unique,
         message: "UNIQUE constraint failed: zb_items.v",
         table: "zb_items",
         columns: ["v"]
       }}
    )
  end

  defp vanished_table_error do
    Error.wrap(
      {:constraint_violation,
       %{
         kind: :constraint_unique,
         message: "UNIQUE constraint failed: gone.v",
         table: "gone",
         columns: ["v"]
       }}
    )
  end

  defp small_budget_error do
    Error.wrap(
      {:constraint_violation,
       %{
         kind: :constraint_unique,
         message: "UNIQUE constraint failed: sb_items.v",
         table: "sb_items",
         columns: ["v"]
       }}
    )
  end

  defp shared_error do
    Error.wrap(
      {:constraint_violation,
       %{
         kind: :constraint_unique,
         message: "UNIQUE constraint failed: shared.col",
         table: "shared",
         columns: ["col"]
       }}
    )
  end

  defp open_conn(tag) do
    path = Path.join(System.tmp_dir!(), "xqlite_uix_#{tag}_#{System.os_time(:nanosecond)}.db")

    for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)

    {:ok, conn} = XqliteNIF.open(path)

    on_exit(fn ->
      XqliteNIF.close(conn)
      for ext <- ["", "-wal", "-shm"], do: File.rm(path <> ext)
    end)

    conn
  end

  defp closed_conn(tag) do
    conn = open_conn(tag)
    :ok = XqliteNIF.close(conn)
    conn
  end

  test "an index that vanishes between the pragma reads degrades instead of shrinking the count" do
    conn = open_conn("vanish")

    {:ok, _} = XqliteNIF.query(conn, "CREATE TABLE vt(v TEXT)", [])
    {:ok, _} = XqliteNIF.query(conn, "CREATE UNIQUE INDEX vanish_ix ON vt(v)", [])

    empty = %{matched: [], expression: []}

    assert {:cont, {:ok, %{matched: ["vanish_ix"], expression: []}}} =
             XqliteEcto3.UniqueIndexNames.budgeted_match(conn, "main", ["v"], "vanish_ix", empty)

    {:ok, _} = XqliteNIF.query(conn, "DROP INDEX vanish_ix", [])

    assert {:halt, {:error, {:index_vanished, "vanish_ix"}}} =
             XqliteEcto3.UniqueIndexNames.budgeted_match(conn, "main", ["v"], "vanish_ix", empty)
  end
end
