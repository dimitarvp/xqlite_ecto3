defmodule XqliteEcto3.MigrationHelpersTest do
  @moduledoc """
  The two CHECK expressions `XqliteEcto3.Migration` writes, judged by SQLite.

  The generated enum values hold no NUL byte: xqlite rejects SQL text that
  carries one.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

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

  describe "enum_check/4 over a list of atoms" do
    test "doubles a single quote inside a value" do
      assert Migration.enum_check(:users, :status, [:active, :"it's"]).check ==
               "status IN ('active', 'it''s')"
    end

    property "is true for each listed value and false for any other" do
      check all(
              texts <- list_of(enum_text(), min_length: 1, max_length: 4),
              other <- enum_text(),
              max_runs: @law_runs
            ) do
        constraint = Migration.enum_check(:items, :value, Enum.map(texts, &String.to_atom/1))
        assert_members(constraint.check, texts, other)
      end
    end
  end

  describe "enum_check/4 over a keyword list" do
    test "keeps the declared order of the integers" do
      assert Migration.enum_check(:tasks, :priority, high: 3, low: 1, med: 2).check ==
               "priority IN (3, 1, 2)"
    end

    property "is true for each listed integer and false for any other" do
      check all(
              values <- list_of({atom(:alphanumeric), int64()}, min_length: 1, max_length: 4),
              other <- int64(),
              max_runs: @law_runs
            ) do
        constraint = Migration.enum_check(:items, :value, values)
        assert_members(constraint.check, Keyword.values(values), other)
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

  test "enum_check/4 raises ArgumentError for an empty values list" do
    assert_raise ArgumentError, fn -> Migration.enum_check(:users, :status, []) end
  end

  test "both checks are NULL for a NULL in the column of a table named by a binary" do
    for constraint <- [
          Migration.enum_check("items", :value, [:active]),
          Migration.array_check("items", :value)
        ] do
      assert %{rows: [[1]]} =
               TestRepo.query!("SELECT (#{constraint.check}) IS NULL FROM (SELECT NULL AS value)")
    end
  end

  describe "create constraint in a migration" do
    setup do
      Ecto.Migrator.up(TestRepo, 20_261_223_005, CheckedColumns, log: false)
    end

    test "enum_check/4 rejects a value outside the list under its default name" do
      assert {:ok, _} = insert("status", "archived")
      assert {:error, error} = insert("status", "deleted")
      assert %Error{details: %Error.Constraint{constraint_name: "status_enum_check"}} = error
    end

    test "array_check/3 rejects JSON that is not an array under the :name it was given" do
      assert {:ok, _} = insert("tags", ~s(["a"]))

      for not_an_array <- [~s({"a":1}), "1", ~s("a"), "null"] do
        assert {:error, error} = insert("tags", not_an_array)
        assert %Error{details: %Error.Constraint{constraint_name: "tags_are_a_list"}} = error
      end
    end
  end

  defp insert(column, value),
    do: TestRepo.query("INSERT INTO helper_checks(#{column}) VALUES (?1)", [value])

  defp assert_members(check, listed, other) do
    for value <- [other | listed] do
      %{rows: [[result]]} = TestRepo.query!("SELECT #{check} FROM (SELECT ?1 AS value)", [value])
      assert result == if(value in listed, do: 1, else: 0)
    end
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
      string(:printable, max_length: 3)
    ]
    |> one_of()
    |> list_of(max_length: 4)
    |> map(&Enum.join/1)
  end
end
