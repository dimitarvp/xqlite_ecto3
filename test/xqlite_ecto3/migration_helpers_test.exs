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

      create(
        constraint(:helper_checks, :status_enum_check,
          check: enum_check(:status, [:active, :archived])
        )
      )

      create(constraint(:helper_checks, :tags_array_check, check: array_check(:tags)))
    end
  end

  describe "enum_check/2 over a list of atoms" do
    test "doubles a single quote inside a value" do
      assert Migration.enum_check(:status, [:active, :"it's"]) == "status IN ('active', 'it''s')"
    end

    property "is true for each listed value and false for any other" do
      check all(
              texts <- list_of(enum_text(), min_length: 1, max_length: 4),
              other <- enum_text(),
              max_runs: @law_runs
            ) do
        check = Migration.enum_check(:value, Enum.map(texts, &String.to_atom/1))
        assert_members(check, texts, other)
      end
    end
  end

  describe "enum_check/2 over a keyword list" do
    test "keeps the declared order of the integers" do
      assert Migration.enum_check(:priority, high: 3, low: 1, med: 2) == "priority IN (3, 1, 2)"
    end

    property "is true for each listed integer and false for any other" do
      check all(
              values <- list_of({atom(:alphanumeric), int64()}, min_length: 1, max_length: 4),
              other <- int64(),
              max_runs: @law_runs
            ) do
        check = Migration.enum_check(:value, values)
        assert_members(check, Keyword.values(values), other)
      end
    end
  end

  describe "enum_check/2 argument validation" do
    test "refuses empty values list" do
      assert_raise ArgumentError, fn ->
        Migration.enum_check(:status, [])
      end
    end

    test "refuses non-atom column" do
      assert_raise ArgumentError, fn ->
        Migration.enum_check("status", [:active])
      end
    end
  end

  test "both expressions are NULL for a NULL in the column" do
    for check <- [Migration.enum_check(:value, [:active]), Migration.array_check(:value)] do
      assert %{rows: [[1]]} =
               TestRepo.query!("SELECT (#{check}) IS NULL FROM (SELECT NULL AS value)")
    end
  end

  describe "create constraint in a migration" do
    setup do
      Ecto.Migrator.up(TestRepo, 20_261_223_005, CheckedColumns, log: false)
    end

    test "enum_check/2 rejects a value outside the list under the constraint's name" do
      assert {:ok, _} = insert("status", "archived")
      assert {:error, error} = insert("status", "deleted")
      assert %Error{details: %Error.Constraint{constraint_name: "status_enum_check"}} = error
    end

    test "array_check/1 rejects JSON that is not an array under the constraint's name" do
      assert {:ok, _} = insert("tags", ~s(["a"]))
      assert {:error, error} = insert("tags", ~s({"a":1}))
      assert %Error{details: %Error.Constraint{constraint_name: "tags_array_check"}} = error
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
