defmodule XqliteEcto3.Migration do
  @moduledoc """
  SQLite-specific migration helpers.

  These helpers are SQLite-specific. Importing them couples your migrations
  to `xqlite_ecto3`. If portability between adapters matters more than
  ergonomics, you can write the equivalent expression yourself — each helper
  documents it in its docstring.

  ## Opt-in philosophy

  Nothing in this module activates automatically. Default migration behavior
  is unchanged: loose schemas stay loose until you ask for a guardrail. The
  common case — `Ecto.Enum` fields where you later want the DB layer to
  reject out-of-set values — gets an ergonomic shortcut via `enum_check/2`.

  ## CHECK constraints

  `enum_check/2` and `array_check/1` return a CHECK expression as a string. Pass it
  as the `:check` option of `Ecto.Migration.constraint/3`, where an expression you
  write yourself goes too:

      create constraint(:users, :status_enum_check,
        check: enum_check(:status, [:active, :archived])
      )

      create constraint(:products, :price_positive, check: "price > 0")

  `Ecto.Changeset.check_constraint/3` takes the same name to turn a violation into
  a changeset error. What SQLite does with such a constraint:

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
  any of those refuses loudly rather than dropping them. A rebuild likewise refuses when a
  *populated* table references the rebuilt one with an `ON DELETE CASCADE`/`SET
  NULL`/`SET DEFAULT` action, since dropping the old table would fire that action
  on the referencing rows.
  """

  @doc """
  Returns the CHECK expression that restricts a column to a fixed set of
  values, matching an `Ecto.Enum`'s declared set.

  Does nothing on its own — pass the string as the `:check` option of
  `Ecto.Migration.constraint/3`.

  ## Parameters

    * `column` — atom column name.
    * `values` — one of:
      * **list of atoms** (e.g. `[:active, :archived]`), matching the
        string-backed form of `Ecto.Enum`. Emits `col IN ('active', 'archived')`.
      * **keyword list** (e.g. `[active: 1, archived: 2]`), matching the
        integer-backed form of `Ecto.Enum`. Emits `col IN (1, 2)` in declared
        order.

  ## With the helper (ergonomic, SQLite-coupled)

      import XqliteEcto3.Migration

      create table(:users) do
        add :status, :string
      end

      create constraint(:users, :status_enum_check,
        check: enum_check(:status, [:active, :archived])
      )

  ## Without the helper (portable across adapters that support CHECK constraints)

      create constraint(:users, :status_enum_check,
        check: "status IN ('active', 'archived')"
      )

  Users make an informed choice per migration.

  ## Examples

      iex> XqliteEcto3.Migration.enum_check(:status, [:active, :archived])
      "status IN ('active', 'archived')"

      iex> XqliteEcto3.Migration.enum_check(:priority, low: 1, med: 2, high: 3)
      "priority IN (1, 2, 3)"

  Raises `ArgumentError` unless `column` is an atom and `values` is a
  non-empty list.
  """
  @spec enum_check(atom(), [atom()] | keyword()) :: String.t()
  def enum_check(column, values) when is_atom(column) and is_list(values) and values != [] do
    "#{column} IN (#{format_values(values)})"
  end

  def enum_check(column, values) do
    raise ArgumentError,
          "enum_check expects an atom column and a non-empty values list, " <>
            "got: #{inspect(column)} and #{inspect(values)}"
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
  Returns the CHECK expression that restricts a column to hold a JSON
  array (any non-array JSON — including objects, scalars, and `null` —
  is rejected). Pass it as the `:check` option of `Ecto.Migration.constraint/3`.

  Pair with `XqliteEcto3.Types.Array` (which stores as JSON TEXT) when
  you want the DB to refuse malformed writes from non-Ecto paths
  (raw SQL, external tools writing to the same file). Opt-in; nothing
  auto-applies.

  ## Parameters

    * `column` — atom column name.

  ## With the helper

      import XqliteEcto3.Migration

      create table(:posts) do
        add :tags, :string
      end

      create constraint(:posts, :tags_array_check, check: array_check(:tags))

  ## Without the helper

      create constraint(:posts, :tags_array_check, check: "json_type(tags) = 'array'")

  ## Examples

      iex> XqliteEcto3.Migration.array_check(:tags)
      "json_type(tags) = 'array'"
  """
  @spec array_check(atom()) :: String.t()
  def array_check(column) when is_atom(column), do: "json_type(#{column}) = 'array'"
end
