defmodule XqliteEcto3.ConstraintsTest do
  use XqliteEcto3.AdapterCase, async: true

  import Ecto.Changeset

  defmodule CU do
    use XqliteEcto3.TestSchemas.StandardUser, table: "constr_users"
  end

  defmodule CP do
    use Ecto.Schema

    import Ecto.Changeset

    schema "constr_posts" do
      field(:title, :string)
      field(:body, :string)
      belongs_to(:user, XqliteEcto3.ConstraintsTest.CU)
      timestamps()
    end

    def changeset(post, attrs \\ %{}),
      do: post |> cast(attrs, [:title, :body, :user_id]) |> validate_required([:title])
  end

  defmodule CC do
    use Ecto.Schema

    import Ecto.Changeset

    schema "constr_constrained" do
      field(:value, :integer)
      field(:label, :string)
    end

    def changeset(struct, attrs \\ %{}),
      do: struct |> cast(attrs, [:value, :label]) |> validate_required([:label])
  end

  defmodule CheckMigration do
    use Ecto.Migration

    def change do
      create table(:constr_migrated) do
        add(:value, :integer)
        add(:label, :string)
      end

      create(constraint(:constr_migrated, :value_must_be_positive, check: "value > 0"))
    end
  end

  setup_all do
    create_table!(
      "constr_users",
      user_columns(),
      ["CREATE UNIQUE INDEX IF NOT EXISTS constr_users_email_index ON constr_users(email)"]
    )

    create_table!("constr_posts", post_columns("constr_users"))

    create_table!(
      "constr_constrained",
      "id INTEGER PRIMARY KEY AUTOINCREMENT, value INTEGER CHECK(value > 0), label TEXT NOT NULL"
    )
  end

  setup do
    clear_tables!(["constr_posts", "constr_users", "constr_constrained"])
  end

  # ---------------------------------------------------------------------------
  # Unique constraint
  # ---------------------------------------------------------------------------

  test "unique_constraint on changeset catches duplicate email" do
    {:ok, _} = Repo.insert(CU.changeset(%CU{}, %{name: "Alice", email: "a@b.com"}))

    result =
      %CU{}
      |> CU.changeset(%{name: "Bob", email: "a@b.com"})
      |> unique_constraint(:email)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {msg, opts} = changeset.errors[:email]
    assert msg == "has already been taken"
    assert opts[:constraint] == :unique
  end

  test "unique_constraint with custom name option" do
    {:ok, _} = Repo.insert(CU.changeset(%CU{}, %{name: "Alice", email: "a@b.com"}))

    result =
      %CU{}
      |> CU.changeset(%{name: "Bob", email: "a@b.com"})
      |> unique_constraint(:email, name: "constr_users_email_index")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {msg, opts} = changeset.errors[:email]
    assert msg == "has already been taken"
    assert opts[:constraint] == :unique
    assert opts[:constraint_name] == "constr_users_email_index"
  end

  test "unique_constraint does not fire when value is unique" do
    result =
      %CU{}
      |> CU.changeset(%{name: "Alice", email: "unique@b.com"})
      |> unique_constraint(:email)
      |> Repo.insert()

    assert {:ok, _} = result
  end

  test "unique_constraint on update catches duplicate" do
    {:ok, _} = Repo.insert(CU.changeset(%CU{}, %{name: "Alice", email: "taken@b.com"}))
    {:ok, bob} = Repo.insert(CU.changeset(%CU{}, %{name: "Bob", email: "bob@b.com"}))

    result =
      bob
      |> CU.changeset(%{email: "taken@b.com"})
      |> unique_constraint(:email)
      |> Repo.update()

    assert {:error, changeset} = result
    assert {msg, opts} = changeset.errors[:email]
    assert msg == "has already been taken"
    assert opts[:constraint] == :unique
  end

  # ---------------------------------------------------------------------------
  # Foreign key constraint
  #
  # SQLite itself only says "FOREIGN KEY constraint failed" with no
  # table/column info. The TestRepo runs with rich_fk_diagnostics: true,
  # so the adapter replays the failure under deferred enforcement and
  # synthesizes the Ecto-convention constraint name —
  # foreign_key_constraint/3 matches like it does on PostgreSQL.
  # ---------------------------------------------------------------------------

  test "FK violation raises ConstraintError when the changeset declares no constraint" do
    error =
      assert_raise Ecto.ConstraintError, fn ->
        %CP{}
        |> CP.changeset(%{title: "Orphan", user_id: 999_999})
        |> Repo.insert()
      end

    assert error.type == :foreign_key
    assert error.constraint == "constr_posts_user_id_fkey"
  end

  test "FK violation converts to a changeset error via foreign_key_constraint/2" do
    result =
      %CP{}
      |> CP.changeset(%{title: "Orphan", user_id: 999_999})
      |> foreign_key_constraint(:user_id)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {msg, opts} = changeset.errors[:user_id]
    assert msg == "does not exist"
    assert opts[:constraint] == :foreign
    assert opts[:constraint_name] == "constr_posts_user_id_fkey"
  end

  test "FK allows valid reference" do
    {:ok, user} = Repo.insert(CU.changeset(%CU{}, %{name: "Owner"}))

    result =
      %CP{}
      |> CP.changeset(%{title: "Valid post", user_id: user.id})
      |> Repo.insert()

    assert {:ok, post} = result
    assert post.user_id == user.id
  end

  # ---------------------------------------------------------------------------
  # Check constraint
  #
  # SQLite reports a named CHECK by its name and an unnamed one by its
  # expression text (e.g., "value > 0").
  # ---------------------------------------------------------------------------

  test "check_constraint on changeset catches violation" do
    result =
      %CC{}
      |> CC.changeset(%{value: -5, label: "negative"})
      |> check_constraint(:value, name: "value > 0")
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:value]
    assert opts[:constraint] == :check
  end

  test "check_constraint allows valid values" do
    result =
      %CC{}
      |> CC.changeset(%{value: 10, label: "positive"})
      |> check_constraint(:value, name: "value > 0")
      |> Repo.insert()

    assert {:ok, _} = result
  end

  test "a migration's check constraint reaches the changeset and rolls back" do
    version = 20_261_223_001
    assert :ok = Ecto.Migrator.up(TestRepo, version, CheckMigration, log: false)

    result =
      %CC{}
      |> Ecto.put_meta(source: "constr_migrated")
      |> CC.changeset(%{value: -5, label: "negative"})
      |> check_constraint(:value, name: :value_must_be_positive)
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {_msg, opts} = changeset.errors[:value]
    assert opts[:constraint] == :check
    assert opts[:constraint_name] == "value_must_be_positive"

    assert :ok = Ecto.Migrator.down(TestRepo, version, CheckMigration, log: false)
    assert %{rows: []} = TestRepo.query!("PRAGMA table_info(constr_migrated)")
  end

  test "a CHECK without a name raises ConstraintError when the changeset declares none" do
    assert_raise Ecto.ConstraintError, fn ->
      %CC{} |> CC.changeset(%{value: -5, label: "negative"}) |> Repo.insert()
    end
  end

  describe "create constraint on a table that holds rows" do
    setup do
      TestRepo.query!("CREATE TABLE constr_held (id INTEGER PRIMARY KEY, value INTEGER)")
      :ok
    end

    test "rows that pass the check take the constraint" do
      TestRepo.query!("INSERT INTO constr_held(value) VALUES (1), (2)")

      assert {:ok, _} = ddl({:create, held_check()})
      assert {:error, %XqliteEcto3.Error{type: :constraint_violation}} = insert_held(0)
    end

    test "a row that fails the check rejects the constraint" do
      TestRepo.query!("INSERT INTO constr_held(value) VALUES (0)")

      assert {:error, %XqliteEcto3.Error{type: :constraint_violation}} =
               ddl({:create, held_check()})
    end

    # SQLite 3.53 rejects the constraint for a row whose check is NULL, although
    # the same row is accepted once the constraint is in place.
    test "a row whose check is NULL rejects the constraint, and is accepted after it" do
      TestRepo.query!("INSERT INTO constr_held(value) VALUES (NULL)")

      assert {:error, %XqliteEcto3.Error{type: :constraint_violation}} =
               ddl({:create, held_check()})

      TestRepo.query!("DELETE FROM constr_held")
      assert {:ok, _} = ddl({:create, held_check()})
      assert {:ok, _} = insert_held(nil)
    end

    test "a column the check names stays until the constraint is dropped" do
      table = %Ecto.Migration.Table{name: "constr_held"}
      assert {:ok, _} = ddl({:create, held_check()})

      assert {:error, %XqliteEcto3.Error{type: :sqlite_failure}} =
               ddl({:alter, table, [{:remove, :value}]})

      assert {:ok, _} = ddl({:drop, held_check(), :restrict})
      assert {:ok, _} = ddl({:alter, table, [{:remove, :value}]})
    end
  end

  defp held_check do
    %Ecto.Migration.Constraint{table: "constr_held", name: :value_positive, check: "value > 0"}
  end

  defp insert_held(value) do
    TestRepo.query("INSERT INTO constr_held(value) VALUES (?1)", [value])
  end

  defp ddl(command) do
    [statement] = XqliteEcto3.Connection.execute_ddl(command)
    statement |> IO.iodata_to_binary() |> TestRepo.query()
  end

  # ---------------------------------------------------------------------------
  # NOT NULL — surfaces the structured error; Ecto has nothing to match
  # ---------------------------------------------------------------------------

  test "NOT NULL violation raises the structured error with table and column" do
    error =
      assert_raise XqliteEcto3.Error, fn ->
        Repo.insert(%CU{name: nil})
      end

    assert %XqliteEcto3.Error.Constraint{
             subtype: :constraint_not_null,
             table: "constr_users",
             columns: ["name"]
           } = error.details
  end

  test "a detail-less virtual-table violation maps to no constraint, not a nil name" do
    Repo.query!("CREATE VIRTUAL TABLE cfts USING fts5(body)")
    Repo.query!("INSERT INTO cfts(rowid, body) VALUES (1, 'a')")

    error =
      assert_raise XqliteEcto3.Error, fn ->
        Repo.query!("INSERT INTO cfts(rowid, body) VALUES (1, 'b')")
      end

    assert error.details.subtype == :constraint_primary_key
    assert XqliteEcto3.Connection.to_constraints(error, []) == []
  end

  test "a rowid uniqueness violation maps like a primary key violation" do
    error = %XqliteEcto3.Error{
      type: :constraint_violation,
      message: "UNIQUE constraint failed: rowid_only.rowid",
      details: %XqliteEcto3.Error.Constraint{
        subtype: :constraint_rowid,
        table: "rowid_only",
        columns: ["rowid"]
      }
    }

    assert XqliteEcto3.Connection.to_constraints(error, []) == [unique: "rowid_only_rowid_index"]
  end

  test "a live rowid uniqueness violation classifies as :constraint_rowid" do
    Repo.query!("CREATE TABLE rowid_only (a TEXT)")
    Repo.query!("INSERT INTO rowid_only (rowid, a) VALUES (1, 'x')")

    error =
      assert_raise XqliteEcto3.Error, fn ->
        Repo.query!("INSERT INTO rowid_only (rowid, a) VALUES (1, 'y')")
      end

    assert error.details.subtype == :constraint_rowid
    assert error.details.table == "rowid_only"
    assert error.details.columns == ["rowid"]

    assert XqliteEcto3.Connection.to_constraints(error, []) == [
             unique: "rowid_only_rowid_index"
           ]
  end

  test "NOT NULL caught by changeset validate_required" do
    result =
      %CU{}
      |> CU.changeset(%{})
      |> Repo.insert()

    assert {:error, changeset} = result
    assert {msg, opts} = changeset.errors[:name]
    assert msg == "can't be blank"
    assert opts[:validation] == :required
  end

  describe "error statement field" do
    test "a failing statement is carried on the error" do
      sql = "INSERT INTO cs_no_such_table_anywhere VALUES (1)"

      assert {:error, %XqliteEcto3.Error{type: :no_such_table, statement: ^sql}} =
               Repo.query(sql)
    end
  end
end
