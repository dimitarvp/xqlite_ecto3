defmodule XqliteEcto3.MigrationHelpersTest do
  @moduledoc """
  The two CHECK expressions `XqliteEcto3.Migration` writes, judged by SQLite.

  The generated enum values hold no NUL byte: xqlite rejects SQL text that
  carries one.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  alias Ecto.Migration.Table
  alias XqliteEcto3.Error
  alias XqliteEcto3.Migration

  doctest XqliteEcto3.Migration

  @law_runs 2000
  @min_int64 -9_223_372_036_854_775_808
  @max_int64 9_223_372_036_854_775_807

  defmodule CheckedColumns do
    use Ecto.Migration

    import XqliteEcto3.Migration

    def change do
      create table(:helper_checks) do
        add(:status, :string)
        add(:tags, :string)
      end

      create(enum_check(:helper_checks, :status, [:active, :archived]))
      create(array_check(:helper_checks, :tags, name: :tags_are_a_list))
    end
  end

  describe "enum_check/4" do
    test "writes names and strings as text, integers as numbers and the column quoted" do
      for {values, list} <- [
            {[:active, :"it's"], "'active', 'it''s'"},
            {[mail: "email", tel: "it's"], "'email', 'it''s'"},
            {[high: 3, low: 1, med: 2], "3, 1, 2"}
          ] do
        assert Migration.enum_check(:users, :order, values).check == ~s|"order" IN (#{list})|
      end
    end

    property "the column takes each declared value and refuses any other" do
      check all(
              column <- member_of([:order, :group, :select, :check, :default, :"a \"b\" 'c'"]),
              {type, member} <- member_of(string: enum_text(), integer: int64()),
              declared <- list_of(member, min_length: 1, max_length: 4),
              other <- member,
              names? <- boolean(),
              max_runs: @law_runs
            ) do
        to_value = if names? and type == :string, do: &String.to_atom/1, else: &{:name, &1}
        values = Enum.map(declared, to_value)
        TestRepo.query!("DROP TABLE IF EXISTS enum_law")
        ddl!({:create, %Table{name: "enum_law"}, [{:add, column, type, []}]})
        ddl!({:create, Migration.enum_check("enum_law", column, values, name: :enum_law)})

        for value <- [other | declared] do
          judge = "SELECT ?1 IN (#{Enum.map_join(declared, ", ", fn _ -> "?" end)})"
          %{rows: [[declared?]]} = TestRepo.query!(judge, [value | declared])

          case TestRepo.query("INSERT INTO enum_law VALUES (?1)", [value]) do
            {:ok, _} -> assert declared? == 1
            {:error, error} -> assert {declared?, refused_by(error)} == {0, "enum_law"}
          end
        end
      end
    end
  end

  describe "both helpers raise ArgumentError for" do
    test "a :name that is neither an atom nor a non-empty string" do
      for name <- [nil, "", 1] do
        assert_raise ArgumentError, fn ->
          Migration.enum_check(:users, :status, [:active], name: name)
        end

        assert_raise ArgumentError, fn -> Migration.array_check(:posts, :tags, name: name) end
      end
    end

    test "a table that is neither an atom nor a binary" do
      assert_raise ArgumentError, fn -> Migration.enum_check(1, :status, [:active]) end
      assert_raise ArgumentError, fn -> Migration.array_check(1, :tags) end
    end

    test "a column that is no atom" do
      assert_raise ArgumentError, fn -> Migration.enum_check(:users, "status", [:active]) end
      assert_raise ArgumentError, fn -> Migration.array_check(:posts, "tags") end
    end

    test "an option other than :name" do
      assert_raise ArgumentError, fn ->
        Migration.enum_check(:users, :status, [:active], validate: false)
      end

      assert_raise ArgumentError, fn -> Migration.array_check(:posts, :tags, validate: false) end
    end
  end

  test "enum_check/4 raises ArgumentError for no value and for one that is no string or integer" do
    for values <- [[], [1.5], [basic: 1.5], [basic: :low], [{"basic", 1}]] do
      assert_raise ArgumentError, fn -> Migration.enum_check(:users, :status, values) end
    end
  end

  test "both checks are NULL for a NULL in a column that has a keyword for its name" do
    for %{check: check} <- [
          Migration.enum_check("items", :order, [:active]),
          Migration.array_check("items", :order)
        ] do
      assert %{rows: [[1]]} =
               TestRepo.query!(~s|SELECT (#{check}) IS NULL FROM (SELECT NULL AS "order")|)
    end
  end

  describe "create constraint in a migration" do
    setup do
      Ecto.Migrator.up(TestRepo, 20_261_223_005, CheckedColumns, log: false)
    end

    test "enum_check/4 rejects a value outside the list under its default name" do
      assert {:ok, _} = insert("status", "archived")
      assert {:error, error} = insert("status", "deleted")
      assert refused_by(error) == "status_enum_check"
    end

    test "array_check/3 rejects text that is no strict JSON array under the :name it was given" do
      assert {:ok, _} = insert("tags", ~s(["a"]))

      for refused <- [~s({"a":1}), "1", ~s("a"), "null", "[1,]", "['a']", "[NaN]", "a", ""] do
        assert {:error, error} = insert("tags", refused)
        assert refused_by(error) == "tags_are_a_list"
      end
    end
  end

  defp insert(column, value),
    do: TestRepo.query("INSERT INTO helper_checks(#{column}) VALUES (?1)", [value])

  defp refused_by(%Error{details: %Error.Constraint{constraint_name: name}}), do: name

  defp ddl!(command) do
    {:ok, []} = XqliteEcto3.execute_ddl(Ecto.Adapter.lookup_meta(TestRepo), command, [])
  end

  defp int64 do
    one_of([
      integer(),
      integer(@min_int64..@max_int64),
      member_of([@min_int64, @min_int64 + 1, @max_int64 - 1, @max_int64])
    ])
  end

  defp enum_text do
    [
      member_of(["'", "''", "\"", "\\", " ", ",", ")", "--", "?1", "é", "日本", "active"]),
      member_of(["NULL", "order", "check", "OR 1=1", "01", "1", "CURRENT_DATE"]),
      string(:printable, max_length: 3)
    ]
    |> one_of()
    |> list_of(max_length: 4)
    |> map(&Enum.join/1)
  end
end
