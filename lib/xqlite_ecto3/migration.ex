defmodule XqliteEcto3.Migration do
  @moduledoc """
  SQLite-specific migration helpers.

  These helpers are SQLite-specific. Importing them couples your migrations
  to `xqlite_ecto3`. If portability between adapters matters more than
  ergonomics, you can write the equivalent constraint yourself — each helper
  documents it in its docstring.

  ## Opt-in philosophy

  Nothing in this module activates automatically. Default migration behavior
  is unchanged: loose schemas stay loose until you ask for a guardrail. The
  common case — `Ecto.Enum` fields where you later want the DB layer to
  reject out-of-set values — gets an ergonomic shortcut via `enum_check/4`.

  ## CHECK constraints

  `enum_check/4` and `array_check/3` return an `Ecto.Migration.Constraint`: the
  table, the constraint's name and the CHECK expression. Pass it to `create`:

      create enum_check(:users, :status, [:active, :archived])

  The equivalent without the helper, which is also the way to write any other CHECK:

      create constraint(:users, :status_enum_check,
        check: "status IN ('active', 'archived')"
      )

  `Ecto.Changeset.check_constraint/3` takes the same name to turn a violation into
  a changeset error:

      changeset |> check_constraint(:status, name: :status_enum_check)

  What SQLite does with such a constraint:

    * Adding it checks every row the table holds. SQLite rejects the constraint
      when one of them fails the check.
    * The bundled SQLite 3.53 also rejects it when the check is NULL for one of
      those rows, and both helpers give NULL for a NULL in the column. A later
      insert or update whose check is NULL is accepted.
    * A column that the check uses cannot be removed. Run `drop constraint` before
      `remove`.
    * A table that carries a CHECK cannot be rebuilt (see below), so `modify`
      raises on it until the constraint is dropped.

  ## SQLite limitation to be aware of

  SQLite cannot modify a column in place; that requires a full table rebuild
  (create temp, copy rows, drop, rename, recreate indexes / triggers).
  `xqlite_ecto3` ships an opt-in rebuild behind `support_alter_via_table_rebuild:
  true`. It reconstructs the primary key (single-column and composite), foreign
  keys, and UNIQUE constraints from the structural pragmas, so those survive the
  rebuild. CHECK constraints, COLLATE clauses, generated columns, `DEFERRABLE`
  foreign keys, `ON CONFLICT` clauses, and the `WITHOUT ROWID` / `STRICT` table
  options cannot be reconstructed structurally, so a rebuild of a table declaring
  any of those refuses loudly rather than dropping them. A column created or
  added with `collation:` writes a COLLATE clause, so no `modify` works on its
  table afterwards. A `modify` cannot set a collation, and an `add` that sets one
  needs an `alter` block without a `modify`: both raise before anything changes.
  A rebuild likewise refuses when a
  *populated* table references the rebuilt one with an `ON DELETE CASCADE`/`SET
  NULL`/`SET DEFAULT` action, since dropping the old table would fire that action
  on the referencing rows.
  """

  @doc """
  Returns the CHECK constraint that restricts a column to a fixed set of
  values, matching an `Ecto.Enum`'s declared set.

  Does nothing on its own — pass it to `Ecto.Migration.create/1`.

  ## Parameters

    * `table` — atom or string table name.
    * `column` — atom column name.
    * `values` — one of:
      * **list of atoms** (e.g. `[:active, :archived]`), matching the
        string-backed form of `Ecto.Enum`. Emits `col IN ('active', 'archived')`.
      * **keyword list** (e.g. `[active: 1, archived: 2]`), matching the
        integer-backed form of `Ecto.Enum`. Emits `col IN (1, 2)` in declared
        order.
    * `opts` — the one option is `:name`, the constraint's name. Without it the
      name is `"<column>_enum_check"`. It takes an atom or a non-empty string.

  ## With the helper (ergonomic, SQLite-coupled)

      import XqliteEcto3.Migration

      create table(:users) do
        add :status, :string
      end

      create enum_check(:users, :status, [:active, :archived])

  ## Without the helper (portable across adapters that support CHECK constraints)

      create constraint(:users, :status_enum_check,
        check: "status IN ('active', 'archived')"
      )

  Users make an informed choice per migration.

  ## In the changeset

      changeset |> check_constraint(:status, name: :status_enum_check)

  ## Examples

      iex> XqliteEcto3.Migration.enum_check(:users, :status, [:active, :archived])
      %Ecto.Migration.Constraint{
        table: "users",
        name: "status_enum_check",
        check: "status IN ('active', 'archived')"
      }

      iex> XqliteEcto3.Migration.enum_check(:tasks, :priority, low: 1, high: 3).check
      "priority IN (1, 3)"

  Raises `ArgumentError` for any other option, and unless `table` is an atom or
  a string, `column` is an atom and `values` is a non-empty list.
  """
  @spec enum_check(atom() | String.t(), atom(), [atom()] | keyword(), keyword()) ::
          Ecto.Migration.Constraint.t()
  def enum_check(table, column, values, opts \\ [])

  def enum_check(table, column, values, opts)
      when (is_atom(table) or is_binary(table)) and is_atom(column) and is_list(values) and
             values != [] do
    check = "#{column} IN (#{format_values(values)})"
    build_constraint(table, "#{column}_enum_check", check, opts)
  end

  def enum_check(table, column, values, _opts) do
    raise ArgumentError,
          "enum_check expects an atom or string table, an atom column and a non-empty " <>
            "values list, got: #{inspect(table)}, #{inspect(column)} and #{inspect(values)}"
  end

  defp format_values([{key, _v} | _] = kv) when is_atom(key) do
    kv |> Keyword.values() |> Enum.map_join(", ", &to_string/1)
  end

  defp format_values(atoms) when is_list(atoms) do
    atoms
    |> Enum.map(&to_string/1)
    |> Enum.map_join(", ", &"'#{String.replace(&1, "'", "''")}'")
  end

  @doc """
  Returns the CHECK constraint that restricts a column to hold a JSON
  array (any non-array JSON — including objects, scalars, and `null` —
  is rejected). Pass it to `Ecto.Migration.create/1`.

  Pair with `XqliteEcto3.Types.Array` (which stores as JSON TEXT) when
  you want the DB to refuse malformed writes from non-Ecto paths
  (raw SQL, external tools writing to the same file). Opt-in; nothing
  auto-applies.

  ## Parameters

    * `table` — atom or string table name.
    * `column` — atom column name.
    * `opts` — the one option is `:name`, the constraint's name. Without it the
      name is `"<column>_array_check"`. It takes an atom or a non-empty string.

  ## With the helper

      import XqliteEcto3.Migration

      create table(:posts) do
        add :tags, :string
      end

      create array_check(:posts, :tags)

  ## Without the helper

      create constraint(:posts, :tags_array_check, check: "json_type(tags) = 'array'")

  ## In the changeset

      changeset |> check_constraint(:tags, name: :tags_array_check)

  ## Examples

      iex> XqliteEcto3.Migration.array_check(:posts, :tags)
      %Ecto.Migration.Constraint{
        table: "posts",
        name: "tags_array_check",
        check: "json_type(tags) = 'array'"
      }

  Raises `ArgumentError` for any other option, and unless `table` is an atom or
  a string and `column` is an atom.
  """
  @spec array_check(atom() | String.t(), atom(), keyword()) :: Ecto.Migration.Constraint.t()
  def array_check(table, column, opts \\ [])

  def array_check(table, column, opts)
      when (is_atom(table) or is_binary(table)) and is_atom(column) do
    build_constraint(table, "#{column}_array_check", "json_type(#{column}) = 'array'", opts)
  end

  def array_check(table, column, _opts) do
    raise ArgumentError,
          "array_check expects an atom or string table and an atom column, " <>
            "got: #{inspect(table)} and #{inspect(column)}"
  end

  defp build_constraint(table, default_name, check, opts) do
    opts
    |> Keyword.validate!(name: default_name)
    |> Keyword.fetch!(:name)
    |> named_constraint(table, check)
  end

  defp named_constraint(name, table, check)
       when (is_atom(name) and not is_nil(name)) or (is_binary(name) and name != "") do
    Ecto.Migration.constraint(table, name, check: check)
  end

  defp named_constraint(name, _table, _check) do
    raise ArgumentError,
          "the :name of a constraint is an atom or a non-empty string, got: #{inspect(name)}"
  end
end
