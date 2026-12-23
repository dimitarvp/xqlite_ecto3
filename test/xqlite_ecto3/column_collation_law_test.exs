defmodule XqliteEcto3.ColumnCollationLawTest do
  @moduledoc """
  A column declared with a collation compares the way that collation does,
  whichever statement wrote the column: `CREATE TABLE`, a plain
  `ADD COLUMN`, a `modify` through the table rebuild, or an `add` beside a
  `modify` in one rebuild. SQLite's own `x = y COLLATE name` is the judge.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  alias Ecto.Migration.Table

  @law_runs 2000
  @table %Table{name: "collation_law"}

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

  property "a column compares the way its declared collation does" do
    check all(
            {collation, spelled} <- collation(),
            writer <- member_of([:create, :add, :modify, :add_beside_modify]),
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

  defp write_column!(:modify, opts) do
    ddl!({:create, @table, [{:add, :c, :string, []}]})
    ddl!({:alter, @table, [{:modify, :c, :string, opts}]})
  end

  defp write_column!(:add_beside_modify, opts) do
    ddl!({:create, @table, [{:add, :other, :string, []}]})
    ddl!({:alter, @table, [{:modify, :other, :string, []}, {:add, :c, :string, opts}]})
  end

  defp ddl!(command) do
    {:ok, []} = XqliteEcto3.execute_ddl(Ecto.Adapter.lookup_meta(TestRepo), command, [])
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
