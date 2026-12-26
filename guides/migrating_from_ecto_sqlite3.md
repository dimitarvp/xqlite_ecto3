# Migrating from ecto_sqlite3

XqliteEcto3 is a drop-in adapter for most Phoenix / Ecto applications that
use [ecto_sqlite3](https://github.com/elixir-sqlite/ecto_sqlite3) today.
Schemas, changesets, most queries, and most migrations port unchanged.
The differences that matter fall into three buckets:

1. **Constraint errors** change shape — from opaque strings to structured
   `%XqliteEcto3.Error{}` with typed atoms.
2. **The error of a timed-out query** changes — from `Exqlite.Error` to
   `%DBConnection.ConnectionError{}`. Both adapters cancel the query.
3. **A handful of migration shapes** gain opt-in guardrails — `MODIFY
   COLUMN` becomes possible behind a config flag; `CHECK` helpers
   ship as explicit function calls.

Nothing in this guide is "you must rewrite your code". Most apps flip
the adapter, run their test suite, and move on. Read below for the
spots where the test suite might flag a change.

## Step 1 — swap the dependency

In `mix.exs`:

```diff
 defp deps do
   [
-    {:ecto_sqlite3, "~> 0.x"}
+    {:xqlite_ecto3, github: "dimitarvp/xqlite_ecto3"}
   ]
 end
```

Run `mix deps.get` and `mix deps.unlock --unused`.

## Step 2 — swap the adapter in config

```diff
 # config/config.exs
 config :my_app, MyApp.Repo,
-  adapter: Ecto.Adapters.SQLite3,
+  adapter: XqliteEcto3,
   database: "priv/repo/my_app.db"
```

```diff
 # lib/my_app/repo.ex
 defmodule MyApp.Repo do
-  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.SQLite3
+  use Ecto.Repo, otp_app: :my_app, adapter: XqliteEcto3
 end
```

No other touchpoints. `mix ecto.create`, `mix ecto.migrate`, `Repo.all`,
`Repo.insert_all`, `Repo.transaction`, `Repo.stream` — all work with the
same shape.

## Step 3 — run your test suite

Most suites pass unchanged. When they don't, it's one of the following.

### 3a. Constraint errors are structured

If your code has anything like:

```elixir
try do
  Repo.insert!(changeset)
rescue
  e in RuntimeError ->
    if String.contains?(e.message, "UNIQUE"), do: :duplicate, else: reraise(e, __STACKTRACE__)
end
```

…remove the string match. A changeset needs no rescue: declare the
constraint on it, and `Repo.insert/2` returns the changeset error. An
undeclared one raises `Ecto.ConstraintError`. The calls that take no
changeset (`insert_all`, `update_all`, `delete_all`, `query!`) raise
`%XqliteEcto3.Error{}` with a typed `:type` atom and, for a constraint
violation, an `%XqliteEcto3.Error.Constraint{}` in `details` — its
`subtype`, table, and columns come from SQLite's extended result code,
not from the message:

```elixir
try do
  Repo.insert_all(User, rows)
rescue
  e in XqliteEcto3.Error ->
    case e.details do
      %XqliteEcto3.Error.Constraint{subtype: :constraint_unique} = d -> handle_duplicate(d)
      %XqliteEcto3.Error.Constraint{subtype: :constraint_foreign_key} = d -> handle_missing_parent(d)
      %XqliteEcto3.Error.Constraint{subtype: :constraint_check} = d -> handle_check_violation(d)
      _ -> reraise(e, __STACKTRACE__)
    end
end
```

The changeset mapping (`Ecto.Changeset.unique_constraint/3`,
`foreign_key_constraint/3`, `check_constraint/3`) works the same way
with three deliberate differences.

Unique index names: ecto_sqlite3 always reports Ecto's derived
`<table>_<columns>_index` name, so a bare `unique_constraint(:email)`
matches regardless of what the index is really called. XqliteEcto3
reads the real index name back from the database, like Postgres: when
exactly one unique index covers the violated columns and it carries a
custom name, the changeset must declare it —
`unique_constraint(:email, name: :users_email_uniq)` — or Ecto raises
`Ecto.ConstraintError`. Indexes with Ecto's default names, `UNIQUE`
column constraints, and ambiguous multi-index cases keep matching the
bare declaration; expression indexes always report their real name.
See the `XqliteEcto3.UniqueIndexNames` moduledoc for the full
contract.

Foreign keys: SQLite's FK error names no constraint. After a violation
XqliteEcto3 looks for the rows that caused it and gives the constraint
Ecto's conventional name, `<table>_<column>_fkey`, so
`foreign_key_constraint/3`, `assoc_constraint/3` and
`no_assoc_constraint/3` convert. A violation the changeset does not
declare raises `Ecto.ConstraintError`. When the write itself took longer
than `diagnostics_budget_ms` (500 by default), when the search does not
finish within it, as on a large database, or when the search is turned
off with `rich_fk_diagnostics: false`, the structured
`XqliteEcto3.Error` is raised instead. The README's "Rich FK
diagnostics" says what the search costs.

NOT NULL: a violation raises the structured `XqliteEcto3.Error`
(table and column intact) rather than an `Ecto.ConstraintError` —
Ecto has no `not_null_constraint/3` to declare, so nothing else could
ever match. Catch it before the database with `validate_required/2`.

### 3b. A query past its `:timeout` raises another error

With ecto_sqlite3 (0.27.0, on exqlite 0.44.0) a passed `:timeout` makes
DBConnection disconnect the connection, exqlite cancels the running query
as part of that, and the caller gets `Exqlite.Error` "interrupted".
XqliteEcto3 cancels the query through a cancel token of its own, and the
caller gets `%DBConnection.ConnectionError{reason: :error}`.

Code that rescues `Exqlite.Error` for a timeout has to rescue
`DBConnection.ConnectionError` instead. With both adapters the connection
is closed and opened again, so what lived only on it, such as a temporary
table, is gone.

### 3c. Returned-row ordering in `insert_all`

Both adapters use `INSERT ... RETURNING` for SQLite 3.35+. The returned
row order is implementation-dependent in SQL-land and in practice
matches insertion order for both adapters. If your code depends on a
specific order, add an explicit `ORDER BY` or a `returning:` column set
that includes your ordering key and re-sort in Elixir.

### 3d. `conflict_target` against a partial or expression index

`conflict_target: [:sku]` renders as a bare column list. SQLite matches
that only against a UNIQUE constraint or a plain unique index over
exactly those columns — a **partial** index or an **expression** index
does not match, and the statement fails with `ON CONFLICT clause does
not match any PRIMARY KEY or UNIQUE constraint`.

```elixir
# migration
create index(:items, [:sku], unique: true, where: "active = 1")

# fails — the target is just (sku)
Repo.insert_all(Item, rows, on_conflict: :replace_all, conflict_target: [:sku])

# works — the target repeats the index's own definition
Repo.insert_all(Item, rows,
  on_conflict: :replace_all,
  conflict_target: {:unsafe_fragment, "(sku) WHERE active = 1"}
)
```

Spell the columns and the `WHERE` clause exactly as the migration
declared them. The fragment reaches SQLite untouched, so build it from
literals in your own code, never from user input.

## Step 4 — migration shapes that change

### `:binary_id` storage

ecto_sqlite3 stores `field :id, :binary_id` as a 36-char TEXT string
(the `Ecto.UUID` default form). XqliteEcto3 defaults to the same, but
exposes a global knob:

```elixir
config :xqlite_ecto3, :binary_id_storage, :string  # default, matches ecto_sqlite3
# or
config :xqlite_ecto3, :binary_id_storage, :binary  # 16-byte BLOB storage
```

Under `:binary`, a UUID-shaped value is written as its 16 raw bytes and
read back as the usual 36-char string; a value that is neither 16 bytes
nor a UUID string passes through unchanged. Sixteen raw bytes are not
"not a UUID": `:binary_id` is the adapter's UUID type, so 16 bytes going
in are written as the dashed text under `:string` and kept as themselves
under `:binary`. Only the read side is one-sided — 16 stored bytes are
expanded under `:binary` and handed back as raw bytes under `:string`.
Keep opaque 16-byte identifiers in a `:binary` field.

The setting governs every UUID kind: under `:binary` an `Ecto.UUID`
field is written as the same 16-byte BLOB a `:binary_id` field is, so
the two kinds of column hold the same thing and a join across them
works. `XqliteEcto3.Types.UUID` is the exception, on purpose — it takes
its mode per field.

Under `:binary` a UUID is bound so that SQLite stores a BLOB whatever
the bytes are. Bound as a plain binary, the one UUID in fourteen
thousand whose bytes are valid UTF-8 would be stored as TEXT instead,
and a column holding both classes sorts and compares by class before
value.

Flipping after rows exist is **not transparent** in either direction.
Going to `:binary`: old rows stay TEXT while new rows are BLOBs, and a
lookup by id binds the BLOB form, so it will not find the old rows.
Going back to `:string`: ids written as BLOBs read back as raw bytes
rather than as text. Leave the default unless you're starting fresh or
willing to migrate existing rows — the README's custom types section
carries the two SQL statements that convert one column of UUID texts
into BLOBs and report what they will not convert.

For per-field control (mixed storage across fields), use the escape
hatch — as the primary key, or on any other field:

```elixir
@primary_key {:id, XqliteEcto3.Types.UUID, autogenerate: true, storage: :binary}
schema "tokens" do
  field :device_id, XqliteEcto3.Types.UUID, storage: :string
end
```

### `MODIFY COLUMN` in migrations

ecto_sqlite3 raises on `alter table(:foo) do modify :col, ... end` —
SQLite has no `ALTER TABLE MODIFY COLUMN`. XqliteEcto3 can implement it
via the canonical 12-step rebuild dance (create new, copy, drop, rename,
recreate indexes/triggers, restore AUTOINCREMENT), behind a flag:

```elixir
config :my_app, MyApp.Repo, support_alter_via_table_rebuild: true
```

With the flag off, `modify` still raises — same behaviour as
ecto_sqlite3. Turning the flag on is an explicit opt-in; the cost on
large tables is a full rewrite + re-index.

All changes in one `alter` block batch into a single rebuild — not N
rebuilds for N columns.

### `timestamps()` and other `NOT NULL` adds in `alter table`

ecto_sqlite3 drops `null: false` when an `alter table` block adds a
`:utc_datetime` or `:naive_datetime` column: the migration runs and you
get a nullable column, with nothing said about it. XqliteEcto3 keeps the
constraint and lets SQLite answer, and SQLite answers by row count. On
an empty table the column is added `NOT NULL`. On a table that already
holds rows the add is refused with "Cannot add a NOT NULL column with
default value NULL", raised as `%XqliteEcto3.Error{type:
:sqlite_failure}`. A `CURRENT_TIMESTAMP` default does not help — SQLite
wants a constant one, and that is not constant.

`timestamps()` inside an `alter` block is where this shows up, because
it asks for `type: :naive_datetime, null: false` with no default. Two
things to plan for:

- A migration that ran green under ecto_sqlite3 against a populated
  table now fails. What it used to produce was a nullable column, not
  the one the migration asked for.
- The failure depends on whether the table has rows, so it can pass in
  dev/CI against a fresh database and fail in production.

Split it in three when the table may hold rows — add nullable, backfill,
then tighten under the rebuild flag:

```elixir
alter table(:posts) do
  add :inserted_at, :naive_datetime
  add :updated_at, :naive_datetime
end

execute "UPDATE posts SET inserted_at = CURRENT_TIMESTAMP, updated_at = CURRENT_TIMESTAMP"

alter table(:posts) do
  modify :inserted_at, :naive_datetime, null: false
  modify :updated_at, :naive_datetime, null: false
end
```

A constant default is the shorter way when one fits: `add :at,
:utc_datetime, null: false, default: "2000-01-01 00:00:00"` is accepted
on a populated table and backfills the existing rows with that value.

### `CHECK` constraints via migration helpers

The rebuild-vs-CHECK story around `Ecto.Enum`: if you want the DB to
reject out-of-set values for an `Ecto.Enum` field, ecto_sqlite3 doesn't
give you a shortcut; you write the CHECK manually. XqliteEcto3 ships a
helper that builds the whole constraint from the Enum's value list, and
`create` adds it to the table:

```elixir
import XqliteEcto3.Migration

create table(:users) do
  add :status, :string
end

create enum_check(:users, :status, [:active, :archived, :suspended])
```

The constraint's name is the column's name plus `_enum_check`, here
`status_enum_check`; the `:name` option sets another one. The equivalent
without the helper (nothing in it is specific to XqliteEcto3):

```elixir
create constraint(:users, :status_enum_check,
  check: "status IN ('active', 'archived', 'suspended')"
)
```

Same story for `create array_check(:posts, :tags)`, paired with
`XqliteEcto3.Types.Array`; its name is `tags_array_check`.

The table may already hold rows. SQLite checks each of them and rejects
the constraint when one fails the check.

When a named CHECK fails, SQLite reports the name, and
`check_constraint(:status, name: :status_enum_check)` matches it.
`create constraint` always gives a CHECK its name. An **unnamed** one
comes only from a table created with raw SQL. When it fails, SQLite
writes the constraint's own expression text in the same place, so what
comes back for `CHECK (price > 0)` is `"price > 0"`, and `Repo.insert/2`
raises `Ecto.ConstraintError` unless the changeset declares exactly that
text as the name. Name every CHECK you plan to catch in a changeset.

### `DELETE` with `JOIN`

ecto_sqlite3 raises on `from(... join ...) |> Repo.delete_all()`.
XqliteEcto3 rewrites it as `DELETE FROM t WHERE pk IN (SELECT t0.pk
FROM t AS t0 ...joins... WHERE ...)`.

The rewrite is **conservative**. It raises a structured
`Ecto.QueryError` when the query shape is something it cannot safely
transform — schemaless main source, composite primary key, subquery as
main source. If your tests hit such a shape, you'll see the error at
test time, not runtime.

## Step 5 — features ecto_sqlite3 doesn't have

None of these are required; they exist if you want them:

- **`XqliteEcto3.explain_analyze/3`** — runs an Ecto queryable under
  SQLite's real execution counters: structured runtime stats per scan
  node (rows visited, loops, estimated rows) plus statement-level
  counters (vm_step, memused, sort) plus wall-clock. For raw SQL,
  `XqliteEcto3.with_xqlite/3` hands you the connection for
  `Xqlite.explain_analyze/3`. The closest SQLite has to Postgres's
  `EXPLAIN (ANALYZE)`.
- **Instant / Duration / TimestampTZ / Array** custom types under
  `XqliteEcto3.Types.*`.

## Step 6 — SQLite features the adapter inherits from xqlite

These are xqlite-layer features. Access them through
`XqliteEcto3.with_xqlite/3`, which hands your callback the pooled
connection's raw handle. Not unique to XqliteEcto3, but worth knowing:

- Session extension (changeset capture / apply)
- Online backup with progress + cancellation
- Incremental blob I/O
- `sqlite3_serialize` / `deserialize` for in-memory snapshots
- Full-text search (FTS5) and the JSON functions, both built in
- Extension loading (sqlean functions, SpatiaLite). If a
  stored view, trigger or `CHECK` calls an extension's function, or a view
  searches with the full-text `MATCH`, set `trusted_schema: true` in the
  repo config; the README's Known limitations say why.

## What does NOT change

- Every `mix ecto.*` task works the same.
- `Repo.transaction`, nested transactions via savepoints, `Ecto.Multi`.
- `Ecto.Adapters.SQL.Sandbox` works; set it as the `pool:` in the test
  config. Tests of async modules are correct but take turns, because
  each one holds SQLite's one write lock until it ends. With the default
  settings a test that waits over 5 seconds fails with "database is
  locked"; the README's "Testing" section shows the settings for longer
  waits.
- `Repo.stream/2` via the cursor protocol.
- All the preload / query / subquery / CTE / window function surface,
  except that a CTE with `operation: :update_all` or `:delete_all` and a
  fragment with `columns:` raise `Ecto.QueryError`: SQLite has neither.
  In `union(a, ^b)`, and with `union_all`, `except` and `intersect`, a
  `limit`, `offset` or `order_by` of `b` applies to `b` alone, and a `b`
  that is itself a combination is evaluated first. A recursive CTE that
  reads itself from a `b` with one of these clauses, or with another
  operator inside, raises `Ecto.QueryError`.
- Parameter binding, RETURNING, upsert via `on_conflict`.

## Sanity-check table

| Area | ecto_sqlite3 | XqliteEcto3 |
|---|---|---|
| Adapter module | `Ecto.Adapters.SQLite3` | `XqliteEcto3` |
| Constraint errors | strings in exception messages | `%XqliteEcto3.Error{type, details}` with a typed `details` struct |
| A query past its `:timeout` | cancelled by the disconnect; `Exqlite.Error` | cancelled by its own cancel token; `%DBConnection.ConnectionError{}` |
| `:binary_id` default storage | TEXT (36-char) | TEXT (36-char) — configurable |
| `ALTER ... MODIFY COLUMN` | raises | opt-in table rebuild |
| `alter table` + `timestamps()` | drops `NOT NULL`, column ends up nullable | keeps `NOT NULL`; SQLite refuses the add on a populated table |
| `DELETE` with `JOIN` | raises | conservative rewrite |
| `EXPLAIN ANALYZE` | N/A | `XqliteEcto3.explain_analyze/3` |
| Custom types | `:integer` for booleans, etc. | ditto + optional `XqliteEcto3.Types.*` |
| Shared Ecto suite coverage | comparable | green; documented exclusions |
| `mix ecto.*` tasks | work | work |
| `Ecto.Adapters.SQL.Sandbox` | works | works; tests of async modules take turns |
| Streaming (`Repo.stream/2`) | works | works |

## If something goes wrong

Open an issue at
<https://github.com/dimitarvp/xqlite_ecto3/issues> with the query, the
schema, and the error. The adapter errs on the side of loud structured
errors rather than silent best-effort — if a query shape isn't covered,
you'll see it, and adding coverage is usually a small targeted change.
