defmodule XqliteEcto3.UnsupportedConstraintLawTest do
  @moduledoc """
  `create constraint` renders exactly what SQLite has a statement for: a
  CHECK on an unprefixed table, validated against the rows it holds. Every
  other constraint is an `ArgumentError`, and so is every
  `drop_if_exists constraint`.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ecto.Migration.Constraint
  alias XqliteEcto3.Connection

  @law_runs 2000

  property "only a validated CHECK is created" do
    check all(constraint <- constraint(), max_runs: @law_runs) do
      creatable? =
        is_binary(constraint.check) and is_nil(constraint.exclude) and constraint.validate and
          is_nil(constraint.prefix)

      assert raises?({:create, constraint}) == not creatable?
    end
  end

  property "no constraint is dropped on the condition that it exists" do
    check all(
            constraint <- constraint(),
            mode <- member_of([:restrict, :cascade]),
            max_runs: @law_runs
          ) do
      assert raises?({:drop_if_exists, constraint, mode})
    end
  end

  defp raises?(command) do
    Connection.execute_ddl(command)
    false
  rescue
    ArgumentError -> true
  end

  defp constraint do
    gen all(
          name <- string(:printable, min_length: 1, max_length: 8),
          check <- optional_text(),
          exclude <- optional_text(),
          prefix <- optional_text(),
          comment <- optional_text(),
          validate <- boolean()
        ) do
      %Constraint{
        table: "t",
        name: name,
        check: check,
        exclude: exclude,
        prefix: prefix,
        comment: comment,
        validate: validate
      }
    end
  end

  defp optional_text, do: one_of([constant(nil), string(:printable, max_length: 8)])
end
