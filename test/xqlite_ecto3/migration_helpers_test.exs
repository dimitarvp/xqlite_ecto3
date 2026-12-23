defmodule XqliteEcto3.MigrationHelpersTest do
  use ExUnit.Case, async: true

  alias XqliteEcto3.Migration

  doctest XqliteEcto3.Migration

  describe "enum_check/3 with string-backed values" do
    test "emits IN clause with quoted string values" do
      check = Migration.enum_check(:status, [:active, :archived])
      assert check.name == "status_enum_check"
      assert check.expr == "status IN ('active', 'archived')"
    end

    test "handles single-value enum" do
      check = Migration.enum_check(:role, [:admin])
      assert check.expr == "role IN ('admin')"
    end

    test "preserves declared order" do
      check = Migration.enum_check(:color, [:red, :green, :blue])
      assert check.expr == "color IN ('red', 'green', 'blue')"
    end

    test "allows custom :name option" do
      check = Migration.enum_check(:status, [:active], name: "custom_check")
      assert check.name == "custom_check"
      assert check.expr == "status IN ('active')"
    end
  end

  describe "enum_check/3 with integer-backed keyword values" do
    test "emits IN clause with integer values" do
      check = Migration.enum_check(:priority, low: 1, med: 2, high: 3)
      assert check.name == "priority_enum_check"
      assert check.expr == "priority IN (1, 2, 3)"
    end

    test "preserves declared order of values, not alphabetical" do
      check = Migration.enum_check(:priority, high: 3, low: 1, med: 2)
      assert check.expr == "priority IN (3, 1, 2)"
    end

    test "handles single-pair enum" do
      check = Migration.enum_check(:flag, only: 1)
      assert check.expr == "flag IN (1)"
    end

    test "allows custom :name option" do
      check = Migration.enum_check(:priority, [low: 1], name: "priority_enum_constraint")
      assert check.name == "priority_enum_constraint"
      assert check.expr == "priority IN (1)"
    end
  end

  describe "enum_check/3 argument validation" do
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
end
