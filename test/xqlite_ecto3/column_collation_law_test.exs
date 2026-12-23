defmodule XqliteEcto3.ColumnCollationLawTest do
  @moduledoc """
  A column declared with a collation compares the way that collation does,
  whichever statement wrote the column: `CREATE TABLE` or `ADD COLUMN`.
  SQLite's own `x = y COLLATE name` is the judge.

  SQLite loads a stored table with an unknown collation, and an index names it.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  import XqliteEcto3.RebuildRefusal

  alias Ecto.Migration.Table

  @law_runs 2000
  @table %Table{name: "collation_law"}
  @sqlite_error_missing_collseq 257

  defmodule NocaseMigration do
    use Ecto.Migration

    def up do
      create table(:collation_nocase) do
        add(:name, :string, collation: :nocase)
      end
    end
  end

  test "a migration's collation reaches the column" do
    assert :ok = Ecto.Migrator.up(TestRepo, 20_261_223_004, NocaseMigration, log: false)
    TestRepo.query!("INSERT INTO collation_nocase(name) VALUES ('Alice')")

    assert %{rows: [[1]]} =
             TestRepo.query!("SELECT count(*) FROM collation_nocase WHERE name = 'ALICE'")
  end

  defmodule ModifyMigration do
    use Ecto.Migration

    def up do
      alter(table(:collation_modify), do: modify(:name, :string, collation: :nocase))
    end
  end

  test "a modify with a collation changes nothing and the table still takes a modify" do
    created = "CREATE TABLE collation_modify(name TEXT, other TEXT)"
    TestRepo.query!(created)
    up = fn -> Ecto.Migrator.up(TestRepo, 20_261_224_004, ModifyMigration, log: false) end
    error = assert_refused(:unpreservable_construct, up)
    assert %{construct: :collate, table: "collation_modify", column: "name"} = error
    assert stored_text("collation_modify") == created
    ddl!({:alter, %Table{name: "collation_modify"}, [{:modify, :other, :string, [null: false]}]})
  end

  test "an add with a collation beside a modify changes nothing" do
    created = "CREATE TABLE collation_law(other TEXT)"
    TestRepo.query!(created)

    for op <- [:add, :add_if_not_exists] do
      changes = [{:modify, :other, :string, []}, {op, :c, :string, [collation: :nocase]}]
      error = assert_refused(:unpreservable_construct, fn -> ddl!({:alter, @table, changes}) end)
      assert %{construct: :collate, table: "collation_law", column: "c"} = error
      assert stored_text("collation_law") == created
    end
  end

  test "SQLite looks a hyphenated collation up by its name" do
    create = {:create, @table, [{:add, :c, :string, [collation: "my-collation"]}]}
    error = assert_raise XqliteEcto3.Error, fn -> ddl!(create) end
    assert %{extended_code: @sqlite_error_missing_collseq} = error.details
  end

  property "SQLite reads the collation name the migration wrote" do
    {:ok, conn} = Xqlite.open_in_memory()
    :ok = XqliteNIF.execute_batch(conn, "CREATE TABLE collation_law(c TEXT)")
    :ok = XqliteNIF.execute_batch(conn, "CREATE INDEX law_i ON collation_law(c)")

    check all(name <- string([?\s..?~, ?é], min_length: 1, max_length: 9), max_runs: @law_runs) do
      assert stored_collation(conn, name) == name
    end
  end

  property "a column compares the way its declared collation does" do
    check all(
            {collation, spelled} <- collation(),
            writer <- member_of([:create, :add]),
            {stored, sought} <- near_texts(),
            max_runs: @law_runs
          ) do
      TestRepo.query!("DROP TABLE IF EXISTS collation_law")
      write_column!(writer, collation: spelled)
      TestRepo.query!("INSERT INTO collation_law(c) VALUES (?1)", [stored])

      %{rows: [[found]]} =
        TestRepo.query!("SELECT count(*) FROM collation_law WHERE c = ?1", [sought])

      %{rows: [[equal]]} =
        TestRepo.query!("SELECT ?1 = ?2 COLLATE #{collation}", [stored, sought])

      assert found == equal
    end
  end

  defp write_column!(:create, opts), do: ddl!({:create, @table, [{:add, :c, :string, opts}]})

  defp write_column!(:add, opts) do
    ddl!({:create, @table, [{:add, :other, :string, []}]})
    ddl!({:alter, @table, [{:add, :c, :string, opts}]})
  end

  defp ddl!(command) do
    {:ok, []} = XqliteEcto3.execute_ddl(Ecto.Adapter.lookup_meta(TestRepo), command, [])
  end

  defp stored_text(table) do
    %{rows: [[text]]} = TestRepo.query!("SELECT sql FROM sqlite_schema WHERE name = ?1", [table])
    text
  end

  defp stored_collation(conn, name) do
    create = {:create, @table, [{:add, :c, :string, [collation: name]}]}
    created = create |> XqliteEcto3.Connection.execute_ddl() |> IO.iodata_to_binary()
    store = "UPDATE sqlite_schema SET sql = ?1 WHERE type = 'table'"
    read = "SELECT coll FROM pragma_index_xinfo('law_i') WHERE key"
    :ok = XqliteNIF.execute_batch(conn, "PRAGMA writable_schema = ON")
    {:ok, 1} = XqliteNIF.execute(conn, store, [created])
    :ok = XqliteNIF.execute_batch(conn, "PRAGMA writable_schema = RESET")
    {:ok, %{rows: [[collation]]}} = XqliteNIF.query(conn, read, [])
    collation
  end

  defp collation do
    gen all(
          name <- member_of(["BINARY", "NOCASE", "RTRIM"]),
          lower? <- list_of(boolean(), length: 6),
          form <- member_of([&Function.identity/1, &String.to_atom/1])
        ) do
      spelled = name |> String.graphemes() |> Enum.zip_with(lower?, &recase/2) |> Enum.join()
      {name, form.(spelled)}
    end
  end

  defp recase(letter, true), do: String.downcase(letter)
  defp recase(letter, false), do: letter

  # The accented pair keeps the folding honest: NOCASE folds ASCII only.
  defp near_texts do
    gen all(
          text <- string([?a..?z, ?A..?Z, ?é, ?É], min_length: 1, max_length: 6),
          recased <- member_of([text, String.upcase(text), String.downcase(text)]),
          spaces <- string([?\s], max_length: 2)
        ) do
      {text, recased <> spaces}
    end
  end
end
