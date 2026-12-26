# XqliteEcto3

<!-- Uncomment at first Hex publish:
[![Hex version](https://img.shields.io/hexpm/v/xqlite_ecto3.svg?style=flat)](https://hex.pm/packages/xqlite_ecto3)
[![Hexdocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/xqlite_ecto3)
[![Downloads](https://img.shields.io/hexpm/dt/xqlite_ecto3.svg)](https://hex.pm/packages/xqlite_ecto3)
-->
[![SQLite](https://img.shields.io/badge/SQLite-3.55.0-003B57?logo=sqlite&logoColor=white)](https://sqlite.org/releaselog/3_55_0.html)
[![Ecto](https://img.shields.io/badge/Ecto-~%3E%203.15-6e4a7e)](https://hexdocs.pm/ecto_sql)
[![Elixir](https://img.shields.io/badge/Elixir-~%3E%201.18-4B275F?logo=elixir&logoColor=white)](https://elixir-lang.org)
[![Coverage](https://coveralls.io/repos/github/dimitarvp/xqlite_ecto3/badge.svg?branch=main)](https://coveralls.io/github/dimitarvp/xqlite_ecto3?branch=main)
[![Build Status](https://github.com/dimitarvp/xqlite_ecto3/actions/workflows/ci.yml/badge.svg)](https://github.com/dimitarvp/xqlite_ecto3/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

An Ecto 3.x adapter for SQLite, built on top of [xqlite](https://hex.pm/packages/xqlite). Per-operation cancel tokens wired to Ecto's `:timeout`, structured constraint errors without regex, opt-in compile-time `:telemetry` instrumentation at the DBConnection layer, and opt-in SQLite-flavored migration ergonomics that other adapters do not provide.

> This library is pre-v0.1.0. The public API is stable enough to use but may shift before 1.0.

## Acknowledgements

XqliteEcto3 is inspired by [ecto_sqlite3](https://github.com/elixir-sqlite/ecto_sqlite3), which I treated as the reference implementation for "what an Ecto SQLite adapter should feel like". Its SQL generator and its test-exclusion list are starting points that this adapter diverges from deliberately. If ecto_sqlite3 is working well for your needs today, it is a solid choice — continue using it. XqliteEcto3 exists because I wanted the observability, cancellation, and structured-error surface that xqlite makes possible.

## Why XqliteEcto3?

- **Cancel tokens threaded through `:timeout`.** Ecto's `:timeout` option produces a cancellation signal on the SQLite progress handler. A runaway query dies when you give up on it, and a statement waiting for another connection's lock stops at your deadline or at `busy_timeout`, whichever comes first. A transaction start, a commit and a stream's open that wait for a lock stop at `busy_timeout`, or when the pool closes their connection at the deadline (see the timeout section).
- **Structured constraint errors end-to-end.** All 13 SQLite constraint subtypes map to typed atoms (`:constraint_unique`, `:constraint_foreign_key`, `:constraint_check`, …) with structured details (`table`, `columns`, `index_name`, `constraint_name`) attached. No regex-matching error messages, locale-sensitive or otherwise.
- **Conservative by default, opt-in where it counts.** Loose schemas stay loose. `CHECK` constraints and `MODIFY COLUMN` via table rebuild are off until you ask for them. Migrations that can be safely performed with plain SQL are. Anything that needs the 12-step SQLite rebuild dance is behind `support_alter_via_table_rebuild: true` in your repo config.
- **Custom types live at the adapter layer.** `XqliteEcto3.Types.UUID`, `Instant`, `Duration`, `TimestampTZ`, `Array`, `ExactDecimal`. Each is an `Ecto.Type` or `Ecto.ParameterizedType` module — no magic around how SQLite stores them.
- **Bundled SQLite 3.55.0.** Inherited from xqlite. No system install, no version drift between dev/CI/prod.
- **Shared Ecto suite integration.** The shared `ecto` + `ecto_sql` integration suites run green; every exclusion — tags, single tests, and two whole files — is documented with its reason: a permanent SQLite limitation, a tracked adapter gap, or a deliberate adapter/suite decision (`ECTO_INTEGRATION_TAGS.md` + `test/test_helper.exs` carry the full list).

## Installation

Start from a project with a supervision tree; `mix new my_app --sup`
makes one.

Not on Hex yet — first release is coming. Until then, add the git dep
to your `mix.exs` and run `mix deps.get`:

```elixir
def deps do
  [
    {:xqlite_ecto3, github: "dimitarvp/xqlite_ecto3"}
  ]
end
```

Compatibility: each xqlite_ecto3 release pins exactly one xqlite minor
series, because xqlite is pre-1.0 and its minor is the break slot. The
current pairing is xqlite `~> 0.17.0` (pulled in automatically).

A project that `mix new` made has no `config/` directory, so create it and `config/config.exs` before pasting.
Then configure your repo:

```elixir
# config/config.exs
import Config

config :my_app, ecto_repos: [MyApp.Repo]

config :my_app, MyApp.Repo,
  adapter: XqliteEcto3,
  database: "priv/repo/my_app.db"
```

Keep `ecto_repos` in `config/config.exs`: the `mix ecto.*` tasks read it at compile time, and when it only exists in `config/runtime.exs` they print a warning and silently do nothing.

`pool_size` is Ecto's, and Ecto's default is 10. The adapter adds no default of its own — Ecto merges its own into your repo configuration before the adapter is ever consulted, so one here could never win.

One database cannot be pooled at all: a private in-memory one. `":memory:"`, the empty string, and any `file:` URI that opens an in-memory database without `cache=shared` — the path `:memory:`, or `mode=memory`, which names one — give each connection its own empty database, so a write on one connection is invisible to every other. The adapter refuses that combination when the repo starts — `pool_size: 1`, or the shared-cache URI `file::memory:?cache=shared`, which every connection in the pool opens as the same database.

…or, 12-factor-style, drive it from a URL — the adapter parses `sqlite://` URLs natively, so the standard Phoenix pattern just works:

```elixir
# config/runtime.exs
import Config

if config_env() == :prod do
  config :my_app, MyApp.Repo,
    url: System.fetch_env!("DATABASE_URL")
end
```

Accepts `sqlite:///absolute/path.db?busy_timeout=10000&journal_mode=wal` and similar. See `XqliteEcto3.URL` for the full query-parameter allowlist and error cases. (Ecto's own generic URL parsing would reject these URLs; the adapter injects a default `init/2` into repos that don't define one, translating `:url` before Ecto sees it.) If your repo defines its own `init/2`, put these two lines in it:

```elixir
{url, config} = Keyword.pop(config, :url)
{:ok, if(url, do: Keyword.merge(config, XqliteEcto3.parse_url!(url)), else: config)}
```

Every pooled connection caches prepared statements in an LRU keyed by SQL text (`statement_cache_size`, default 50; `0` disables) — repeated queries skip SQLite's parse/plan step, and timeouts still cancel through the cached path. Cache behavior is observable via `[:xqlite_ecto3, :statement_cache, :hit | :miss | :evicted]` telemetry.

Repo-level observability rounds this out: `XqliteEcto3.txn_state(repo)` and `XqliteEcto3.connection_stats(repo)` observe a pooled connection's transaction state and SQLite's per-connection counters through the pool, and the `hooks:` config below streams per-connection update/WAL/commit/rollback/progress events to a named process — the building blocks for caller-side concurrency strategies.

The adapter validates every configuration value it forwards to a PRAGMA at connect time. An unrecognized value (`journal_mode: :walk`, `foreign_keys: :nonsense`) is a structured connect error — never SQLite's silent fallback to a default. Every such error names the setting it refused as well as the value: `details` is `%{key: :journal_mode, value: :walk}` and the message reads `config journal_mode rejected: :walk`. The same error reaches the `[:xqlite_ecto3, :connect, :stop]` telemetry event as `error_reason`. One read-back caveat: `PRAGMA wal_autocheckpoint` queried through SQL always reports 0, because xqlite's WAL hook occupies SQLite's single slot and emulates the autocheckpoint. Read the effective value with `XqliteEcto3.with_xqlite(repo, &XqliteNIF.get_pragma(&1, "wal_autocheckpoint"))`.

`trusted_schema: true`, or `trusted_schema=true` in a URL, turns SQLite's setting of that name on for every pooled connection, and for the one `mix ecto.load` opens, before anything reads the schema. The setting is off without it, and SQLite then refuses some functions in a stored `CHECK`, generated column, view or trigger: "Known limitations" below says which. Set the option when your database needs one of them and you trust its schema.

Beyond the URL-expressible parameters, the repo configuration also accepts these options:

- `custom_pragmas: [{name, value}]` — arbitrary PRAGMAs applied after the adapter's defaults, so explicit configuration always wins. This option is deliberately configuration-only, not URL-exposed. These pragmas are NOT validated: SQLite silently ignores an unknown pragma name and leniently parses values, so typos are yours to catch. A value no statement can carry fails the connect under xqlite's own reason, with no key named: `:unsupported_data_type` for a bitstring that is no whole number of bytes or a term that is no number, text or atom, `:invalid_utf8_in_string` for bytes that are no UTF-8, `:null_byte_in_string` for text holding a NUL byte, `:integer_out_of_range` for an integer past 64 bits. A `busy_timeout` that is not an integer from 0 to 2_147_483_647 fails as `:invalid_pragma_value`, and so does `:infinity`, which only the `busy_timeout` option takes. A name no PRAGMA can have — anything but ASCII letters, digits and underscores — fails as `:invalid_pragma_name`, with the name as text in `details: %{token: name}`: an atom's text (`:"foo-bar"` comes back as `"foo-bar"`), `""` for `nil`, a binary's bytes as they are.
- `limits: [expr_depth: 300]` — limits SQLite puts on one connection, set on every pooled connection, and on the one `mix ecto.load` opens, before anything reads the schema. The names and values are those of `Xqlite.put_limit/3`, and a limit you do not name keeps the value xqlite opens with. "Known limitations" below says which queries need a higher one and what raising it risks. An entry xqlite refuses fails the connect under xqlite's own reason: `:invalid_limit_category` for a name that is no limit, `:invalid_limit_value` for a number out of range, with `details: %{category: category, value: value}`, and `:invalid_option` for a name given twice or a value that is no keyword list of integers. The maximum of each limit is SQLite's own, 1000 for `:trigger_depth` for example. SQLite would lower a number above it, and raise a `:length` below 30, without an error, so the adapter refuses such a number as `:invalid_limit_value` too, with the number SQLite would keep in `details.in_force`. This option is configuration-only too, not URL-exposed.
- `mode: :readonly` — a read-only pool. The adapter skips its default pragmas that need writes, and writes fail with a structured error of `type: :read_only_database`. For composable read scaling, point a second read-only repo at the same database file.
- `default_transaction_mode: :deferred | :immediate | :exclusive` — the default is `:immediate`, deliberately: write transactions take their lock up front instead of deadlock-prone mid-transaction lock upgrades. This diverges from ecto_sqlite3's `:deferred` default on purpose. Pass `mode:` to `Repo.transaction/2` for a per-transaction override. `mode: :savepoint` works only inside an open transaction. At top level the adapter refuses it: a lone SAVEPOINT runs the transaction `:deferred` and silently discards `default_transaction_mode`. Do not put a transaction mode in the repo configuration key `mode:` — that key only sets the connection mode. The adapter refuses a transaction mode there at connect, with a structured error of `type: :transaction_mode_as_connection_mode` carrying `details: %{key: :mode, value: :immediate}`. The configuration key for transactions stays `default_transaction_mode:`.
- `diagnostics_budget_ms: 500` — the wall-clock allowance, in milliseconds, for each of the two error-path diagnoses: the unique-index-name lookup and the foreign-key replay. Both read the database back on a statement that has already failed while the caller waits, so the allowance is checked before every read and the diagnosis stops as soon as it is spent, degrading to what the adapter knew without it. The failed statement's own `:timeout` caps it: each spends the smaller of this allowance and what that deadline leaves once a 20 ms reserve is set aside, and is skipped when the deadline is already inside the reserve. The foreign-key replay runs the statement again, so it is skipped too when the statement itself ran longer than what it may spend. The foreign-key replay's reads additionally carry a cancel token fired at the allowance, so a `PRAGMA foreign_key_check` scan of a large database stops mid-scan instead of running to the end, and a read waiting for another connection's lock stops at the allowance or at `busy_timeout`, whichever comes first. A unique-index-name lookup's read waits for a lock up to `busy_timeout`, the allowance checked between reads. `0` turns both off. Anything but a non-negative integer is a structured connect error.
- `hooks: [update: MyListener, wal: {MyListener, tag: :my_repo}, progress: {MyListener, every_n: 500}]` — installs xqlite's connection hooks (update, wal, commit, rollback, progress) on every pooled connection at connect time. One listener then hears every write the pool makes that SQLite's update hook reports: it skips a `WITHOUT ROWID` table, the rows a `REPLACE` deletes and a `DELETE` with no `WHERE`, which SQLite truncates without visiting the rows. Subscribers are registered process _names_, so the configuration survives restarts. If a name is not alive when a connection opens, connect fails with a structured error of `type: :hook_subscriber_not_registered` carrying `details: %{key: :hooks, value: name}`. Every kind takes the option `:tag`, an atom that comes back in each message, so one listener can tell two repositories apart; `progress` takes `:every_n` too. A wrong option fails the connect with `type: :invalid_hook_option`. Every message is `{kind, map}` as `t:Xqlite.hook_message/0` lists them, and the map always holds `:tag`, `nil` where the entry gave none. An example is `{:xqlite_update, %{action: action, db_name: db_name, table: table, rowid: rowid, tag: tag}}`, where `db_name` and `table` are the names' bytes as SQLite stores them, which need not be UTF-8.

Define the repo:

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo, otp_app: :my_app, adapter: XqliteEcto3
end
```

Start it under your application's supervisor — add `MyApp.Repo` to the `children` list in `lib/my_app/application.ex`.

Create the database:

```bash
mix ecto.create
```

The file lands at the configured path, here `priv/repo/my_app.db`, relative to the directory the application starts in. SQLite keeps two more files beside it, `my_app.db-wal` and `my_app.db-shm`. Add all of them to `.gitignore`:

```
/priv/repo/*.db
/priv/repo/*.db-*
```

### Migrating from ecto_sqlite3

Drop-in for most schemas and queries. The differences that matter:

- Constraint errors arrive as `%XqliteEcto3.Error{}` with structured fields, not exception messages parsed downstream.
- `Repo.insert_all(..., on_conflict: ..., conflict_target: ...)` and `RETURNING` work identically.
- UUID storage is configurable globally (`config :xqlite_ecto3, :binary_id_storage, :string | :binary`). Default is `:string` (TEXT, 36-char UUIDs) — matches ecto_sqlite3. It governs every UUID field: under `:binary` an `Ecto.UUID` field is stored as the same 16-byte BLOB a `:binary_id` field is.
- `ALTER TABLE ... MODIFY COLUMN` is an opt-in table rebuild behind `support_alter_via_table_rebuild: true`. ecto_sqlite3 has no equivalent.

See [`guides/migrating_from_ecto_sqlite3.md`](guides/migrating_from_ecto_sqlite3.md) for the full walk-through.

## Quickstart

Given a schema:

```elixir
defmodule MyApp.User do
  use Ecto.Schema
  import Ecto.Changeset

  schema "users" do
    field :name, :string
    field :email, :string
    timestamps()
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:name, :email])
    |> validate_required([:name])
    |> unique_constraint(:email)
  end
end
```

And a migration (`mix ecto.gen.migration create_users` creates the file; replace its body with this):

```elixir
defmodule MyApp.Repo.Migrations.CreateUsers do
  use Ecto.Migration

  def change do
    create table(:users) do
      add :name, :string, null: false
      add :email, :string
      timestamps()
    end

    create unique_index(:users, [:email])
  end
end
```

Run it:

```bash
mix ecto.migrate
```

Insert with structured error handling:

```elixir
{:ok, alice} =
  %MyApp.User{}
  |> MyApp.User.changeset(%{name: "Alice", email: "alice@example.com"})
  |> MyApp.Repo.insert()

# Unique constraint violations become typed changeset errors automatically —
# no regex on error messages anywhere in the chain.
{:error, changeset} =
  %MyApp.User{}
  |> MyApp.User.changeset(%{name: "Other", email: "alice@example.com"})
  |> MyApp.Repo.insert()

changeset.errors
# => [email: {"has already been taken", [constraint: :unique, constraint_name: "users_email_index"]}]
```

## Testing

Ecto's SQL sandbox works: each test runs in a transaction that is rolled back at its end. Give the tests a database file of their own and the sandbox's pool:

```elixir
# config/config.exs, below the repo's own configuration
if config_env() == :test do
  config :my_app, MyApp.Repo,
    database: "priv/repo/my_app_test.db",
    pool: Ecto.Adapters.SQL.Sandbox,
    pool_size: System.schedulers_online() * 2,
    busy_timeout: 60_000,
    timeout: 60_000
end
```

Let `mix test` create and migrate that database first:

```elixir
# mix.exs, in the list that project/0 returns
aliases: [test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]]
```

Set the sandbox's mode, and check a connection out for each test in a case template:

```elixir
# test/test_helper.exs
ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(MyApp.Repo, :manual)

defmodule MyApp.DataCase do
  use ExUnit.CaseTemplate

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(MyApp.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end
end
```

```elixir
# test/user_test.exs
defmodule MyApp.UserTest do
  use MyApp.DataCase, async: true

  test "an email is taken once" do
    changeset = MyApp.User.changeset(%MyApp.User{}, %{name: "Alice", email: "alice@example.com"})

    assert {:ok, _} = MyApp.Repo.insert(changeset)
    assert {:error, %{errors: [email: _]}} = MyApp.Repo.insert(changeset)
  end
end
```

`async: true` is correct with SQLite, but it does not make these tests faster. The adapter begins transactions in `:immediate` mode, so a test in the sandbox holds SQLite's one write lock from its checkout to its end, even when it only reads. Tests of async modules therefore take turns, and a test that waits too long for its turn fails. The last three settings above are there for that:

- `busy_timeout` bounds the wait for the lock. After 5 seconds, its default, the test fails with "database is locked".
- `timeout` bounds the whole checkout, 15 seconds by default.
- `pool_size` gives a connection to each module that ExUnit runs at once. With fewer connections, a test that finds none free can fail within a second.

Set the first two longer than the longest wait. ExUnit itself stops a test after 60 seconds, the wait included. In a suite with longer waits, leave `async: true` out: modules without it run one after another and never wait for each other.

## Features

### Adapter surface

Standard Ecto behaviours: `Ecto.Adapter`, `Ecto.Adapter.Queryable`, `Ecto.Adapter.Schema`, `Ecto.Adapter.Transaction`, `Ecto.Adapter.Storage`, `Ecto.Adapter.Migration`, `Ecto.Adapter.Structure`. All the `mix ecto.*` tasks work; all the `Repo.*` functions you'd expect from a PostgreSQL setup work with the same shape.

One call runs exactly one statement. A trailing semicolon, trailing whitespace and a trailing comment are all accepted; a second statement is refused with `%XqliteEcto3.Error{type: :multiple_statements}` and neither statement runs, whether the call came from `Repo.query/3` or from `execute/1` in a migration. To run several statements in one go, use `Xqlite.execute_batch/3`, which waits for a lock and goes on from the statement that met it, through `XqliteEcto3.with_xqlite/3` (see below).

### Cancel tokens wired to `:timeout`

```elixir
MyApp.Repo.all(slow_query, timeout: 5_000)
# => after 5s, the SQLite progress handler fires, the in-flight query aborts,
#    and an %DBConnection.ConnectionError{} surfaces — no zombie queries.
```

Every statement the adapter runs is covered, `Repo.stream/2` included: there the deadline applies to each batch the stream fetches rather than to the stream as a whole (see Streaming below). A client that dies, or whose checkout expires, has its running query cancelled too, whatever that query's `:timeout` is, `:infinity` included.

Through a pool, that same `:timeout` also trips DBConnection's own checkout deadline (the same value), which disconnects and reconnects that connection — standard DBConnection behavior for every adapter, not specific to this one. So connection-local state does not survive a pooled query timeout: temp tables, session `PRAGMA`s, and the prepared-statement cache on that connection are gone, and there is a reconnect cost. What the graceful cancel adds on top is that the blocked query *returns at the deadline* instead of running to completion first — the connection recycles promptly rather than after the runaway query finishes.

`:timeout` bounds how long the **query** runs, not how long your **call** waits. Every SQLite call runs on one of the BEAM's dirty schedulers — the fixed set of OS threads reserved for long native calls — and the cancelled query's reply has to get back to you through them. When those threads are all busy, the wait can run orders of magnitude past the deadline: with every dirty scheduler saturated, a measured 100 ms `:timeout` returned after 11.3 s — 113 times what it asked for. Raising `pool_size` does not help: the queue is on the schedulers, not on the pool.

Pool exhaustion is a separate case, and it is the one a bigger pool does fix: every connection is busy, so the call never reaches SQLite at all. DBConnection's `:queue_target` and `:queue_interval` govern that wait. Both cases raise the same exception and are told apart by its `reason` field, no message parsing:

| what happened | error |
| --- | --- |
| the query was cancelled at its deadline | `%DBConnection.ConnectionError{reason: :error}` |
| the connection was closed under the query, the transaction start or the commit | `%DBConnection.ConnectionError{reason: :error}` |
| no connection came free in time | `%DBConnection.ConnectionError{reason: :queue_timeout}` |

Scheduler saturation shows up as the first row, only later than you asked for. The second row happens when the pool's checkout deadline — which starts when you call, before you are handed a connection — is already spent by the time your query begins: the pool closes that connection while the adapter is still working on it, before SQLite runs the query. It also happens when that deadline passes while a transaction start or a commit waits for another connection's lock. A query that SQLite is already running is cancelled by that close and reports the first row. Each of those carries its own message (`"query timed out"`, `"connection closed during the operation"`, and a third one DBConnection writes when it retires the connection before your call reaches the adapter), but all of them carry `reason: :error` — match on `reason`, never on the text.

A statement that meets another connection's lock waits for it in your process, sleeping between attempts on SQLite's own schedule of 1 to 100 ms, and stops at its `:timeout` or at `busy_timeout` (default 5000 ms), whichever comes first: the deadline answers the first row of the table above, `busy_timeout` a structured `%XqliteEcto3.Error{type: :database_busy}` whose `details.retry` says what to do next (see Living with a single writer). That is any write, and on a rollback-journal database (`journal_mode: :delete` and friends, where a writer locks the whole file) a read as well. The other lock waits carry no cancel token of their own: a transaction start (with the default `:immediate` mode, `BEGIN` takes the write lock), a commit, the prepare of a statement the cache does not hold yet, and a stream's open. They end on `busy_timeout`, or when the pool's checkout deadline closes their connection, whichever comes first. The deadline answers the second row of the table above, which `Repo.transaction/2` raises. When you want the `:database_busy` error instead, set `busy_timeout` below your `:timeout`. It takes milliseconds or `:infinity` (`busy_timeout=infinity` in a URL), which is not forever: it is 2_147_483_647 ms, about 24.8 days, the most SQLite takes. A transaction start that gives up on `busy_timeout` keeps its connection rather than recycling it.

`:timeout` also decides how much of the error path the adapter pays for. When a statement fails, the two diagnoses below read the database back on the same connection and the same clock: each spends the smaller of `diagnostics_budget_ms` and what your deadline leaves once a 20 ms reserve is set aside, and a deadline already inside that reserve skips one whole. The foreign-key replay is skipped too when the statement itself ran longer than what the replay may spend. It also cancels a read that outlives that allowance — its `PRAGMA foreign_key_check` scans every table in the database, so on a large file it stops mid-scan and reports `{:unavailable, :operation_cancelled}` rather than the constraint's details. A skipped unique-index lookup reports the derived index name instead of the real one, so a changeset that declares a custom index name and no derived one raises `Ecto.ConstraintError` — see Real unique index names.

Inside an `Ecto.Adapters.SQL.Sandbox` test, a cancelled **write** also destroys that test's sandbox transaction: SQLite rolls the whole thing back when it interrupts the write, and the driver tears the connection down. What follows depends on pool state — the test either loses ownership outright (later queries report `DBConnection.OwnershipError`, `Sandbox.checkin/1` returns `:not_found`) or continues on a replacement connection whose sandbox transaction is **empty**, so everything the test wrote before the cancel is gone. Either way nothing reaches the database file and the next test checks out normally — but the errors you see after the cancel are about missing state or ownership, not about the timeout that caused them.

### Structured constraint errors

```elixir
now = NaiveDateTime.utc_now(:second)

# insert_all sets no timestamps, so the row carries them
row = %{name: "bob", email: "alice@example.com", inserted_at: now, updated_at: now}

try do
  MyApp.Repo.insert_all(MyApp.User, [row])
rescue
  e in XqliteEcto3.Error ->
    e.type                  # :constraint_violation
    e.details.subtype       # :constraint_unique
    e.details.table         # "users"
    e.details.columns       # ["email"]
end
```

One exception type, a typed payload per error class in `details` —
`Error.Constraint`, `Error.SqliteFailure` (primary + extended result
codes preserved), `Error.Input` (offending SQL + byte offset), `nil`
for plain tag-and-message errors, or a small map for a few named
tags: the extended result code for busy, read-only, schema-changed,
and authorization errors; the column number for a UTF-8 error; the
path and result code for a failed database open. Think Rust enum
variants carrying data, expressed as structs.

A NOT NULL violation raises this structured error too (table and
column intact) rather than an `Ecto.ConstraintError`: Ecto has no
`not_null_constraint/3` to declare, so no changeset could ever match
one. Catch it before the database with `validate_required/2`.

### Rich FK diagnostics

SQLite reports every foreign-key violation as a bare
`FOREIGN KEY constraint failed` — no table, no column, no constraint
name — so on its own it gives `foreign_key_constraint/3` nothing to
match. After a violation the adapter therefore looks for the rows that
caused it, by default. Inside a savepoint that it rolls back at the
end, it reads `PRAGMA foreign_key_check`, runs the failed statement
again with the foreign-key checks deferred, and reads
`PRAGMA foreign_key_check` + `foreign_key_list`. It attaches the exact
violations to the error:

```elixir
e.details.fk_violations
# => [%XqliteEcto3.Error.FkViolation{
#      child_table: "posts", child_rowid: 7,
#      parent_table: "users", child_columns: ["user_id"],
#      parent_columns: ["id"], constraint_name: "posts_user_id_fkey"}]
```

The synthesized name follows Ecto's default convention, so
`foreign_key_constraint(:user_id)` and `assoc_constraint/3` — and
`no_assoc_constraint/3` on a `Repo.delete` of a still-referenced
parent — convert the violation into a changeset error exactly like
PostgreSQL does. A violation the changeset does not declare raises
`Ecto.ConstraintError`. The replay diffs
`foreign_key_check` against a baseline taken inside the savepoint, so
rows that already violated before the statement — orphans written
under `foreign_keys: false` or by another tool — are not blamed on
it. The diff counts violations per `{child table, fk id}` rather than
matching rows one by one, which recovers the `WITHOUT ROWID` case
(every violation in such a table reports a `nil` rowid, so its rows
are identical and only their number moves); when no group grew — a
rowid reused after its orphan was replaced reproduces the orphan's
row exactly — the diagnosis reports
`fk_diagnostics: {:unavailable, :masked_by_baseline}` rather than an
empty list; at most 24 violations are attached, more setting
`fk_diagnostics: {:truncated, total}`. A deferred violation surfacing
at a `COMMIT` is diagnosed in place, without a replay — and with no
baseline to subtract, since there is no pre-transaction scan, so on
that path pre-existing orphans of any table are reported beside the
transaction's own.

A statement that succeeds pays nothing for this. A violation costs one
more run of the statement and two reads of `PRAGMA foreign_key_check`,
each a scan of every table that has a foreign key. The reads stop
after `diagnostics_budget_ms` (500 by default), or earlier when the
statement's `:timeout` leaves less. The second run of the statement
cannot be stopped, so it starts only when the time the first run took, a
wait for a lock included, still fits: once before the first read and once
after it. When it does not fit, the error comes back without violations
and says why, with the time that was left as `allowance_ms`:

```elixir
e.details.fk_diagnostics
# => {:unavailable, {:too_slow_to_run_again, %{first_run_ms: 1026, allowance_ms: 500}}}
```

On one desktop machine a violation took
about 50 ms with a million rows in the tables that have a foreign key,
and about 450 ms with ten million. On a larger database the reads do
not finish in time. The error then arrives as SQLite gave it, with
`fk_diagnostics: {:unavailable, :operation_cancelled}` and no
violations, and the call raises it: nothing converts it into a
changeset error. The same holds for every other failure of the
diagnosis (`fk_diagnostics: {:unavailable, reason}`). To make a
violation fail fast, set a smaller `diagnostics_budget_ms`, which also
shortens the unique-index lookup below, or turn the diagnosis off:

```elixir
config :my_app, MyApp.Repo, rich_fk_diagnostics: false
```

No foreign-key violation then becomes a changeset error: the call
raises `XqliteEcto3.Error`.

Caveat: explicitly named FK constraints still need
`foreign_key_constraint(:field, name: ...)` with the synthesized
name — SQLite does not store FK constraint names.
Three more caveats: under lock contention the replay's reads wait for
the lock until the allowance ends or `busy_timeout` gives up,
whichever comes first, while the replayed write and the savepoint
release that cleans up after it wait on `busy_timeout` alone;
SQLite does not undo `last_insert_rowid()` on
rollback, so after a replay the connection reports the rowid of the
rolled-back phantom row until the next successful insert; and
streamed DML (`Ecto.Adapters.SQL.stream/4`) skips the replay — the
error still classifies as `:constraint_foreign_key`, with
`fk_diagnostics: :not_run`.

### Real unique index names

On a unique violation the adapter reads the table's unique index
names back (one `pragma_table_list` read, then `PRAGMA index_list` +
`index_info`) and reports the real name when exactly one index covers
the violated columns — so
`unique_constraint(:email, name: :users_email_uniq)` converts against
a custom-named index, exactly like PostgreSQL. Indexes with Ecto's
default `<table>_<columns>_index` names and `UNIQUE` column
constraints keep matching a bare `unique_constraint(:email)`; with
several candidate indexes the derived name is reported and every
candidate lands in `e.details.unique_index_names`. An index built
over an expression is the one case SQLite names in the message
itself: that name is emitted, and the lookup fills in the table and
the columns the message left out. Such an index matches no column
list, so a table carrying one beside another unique index can never
be narrowed to a single candidate — `e.details.unique_index_lookup`
then reports `{:ambiguous, names}` and the name SQLite gave, or the
derived one, is emitted. Postgres parity
cuts both ways: a bare `unique_constraint/1` against a custom-named
index raises `Ecto.ConstraintError` — declare the real name (this is
the one changeset difference from ecto_sqlite3, which always derives
the conventional name). The lookup runs only on the error path, costs
one `pragma_table_list` read plus one `index_list` read and one `index_info` read
per unique index on the table, and stops as soon as its allowance is
spent — the smaller of `diagnostics_budget_ms` and what the failed
statement's own `:timeout` leaves once a 20 ms reserve is set aside
for the error path that follows. A failed read, a spent allowance, an
allowance of `0`, a statement whose deadline is already inside that
reserve, a table name that a second database of the connection also
holds, and a violation message a `.` or a `, ` inside a name garbled
all degrade to the derived name — `e.details.unique_index_lookup`
says which happened. One read can still outlast all of it: on a
rollback-journal database a read that meets another connection's
write lock waits for it up to `busy_timeout`, and neither the
allowance nor the reserve ends that wait — the allowance is checked
again only once the read answers — so the call can outstay its
`:timeout` and lose its pooled connection to DBConnection's checkout
deadline.
Its cost is its own
`[:xqlite_ecto3, :unique_index_names]` telemetry span, not time hidden
inside the statement. Streamed DML skips the lookup the same way
(`unique_index_lookup: :not_run`). Full contract in the
`XqliteEcto3.UniqueIndexNames` moduledoc.

### Streaming

```elixir
MyApp.Repo.transaction(fn ->
  MyApp.Repo.stream(MyApp.User, max_rows: 500)
  |> Stream.each(&process/1)
  |> Stream.run()
end)
```

`:max_rows` is the batch size and must be a positive integer; it
defaults to 500 when you give none, and any other value is refused with
`%XqliteEcto3.Error{type: :invalid_batch_size}` on the first batch
rather than replaced with a size you did not ask for.

`:timeout` bounds every batch the stream fetches. The deadline is the
one you give `Repo.stream/2`, or your repo's configured `:timeout` when
the call gives none. A `:timeout` on the surrounding
`Repo.transaction/2` that passes during a fetch cancels that batch too,
because the pool then drops the connection. A batch still running
when its deadline passes is cancelled through the same progress-handler
token a whole statement gets, and the stream raises
`%DBConnection.ConnectionError{reason: :error}` — the error the execute
path reports on a deadline. Each batch gets its own deadline, so the
time earlier batches took never counts against a later one. Left alone,
that raise takes the surrounding transaction down with it; caught inside
the transaction function, the transaction stays usable.

### Telemetry (opt-in, compile-time)

```elixir
# config/config.exs
import Config

config :xqlite, :telemetry_enabled, true
config :xqlite_ecto3, :telemetry_enabled, true
```

The adapter emits `[:xqlite_ecto3, ...]` events at the `DBConnection`
callback layer (connect / disconnect / checkout, begin / commit /
rollback, execute, and the streaming declare / fetch / deallocate) —
spans with integer-nanosecond timings. A repo query fires these and
Ecto's own `[:my_app, :repo, :query]`. It fires none of xqlite's
`[:xqlite, ...]` events, because the adapter calls xqlite's NIF
functions directly; those come from calls you make through the
`Xqlite` module, inside `XqliteEcto3.with_xqlite/3` for example. With
the flags off (the default) no telemetry call exists in the compiled
bytecode.
OpenTelemetry plugs in downstream via `opentelemetry_telemetry` — no
adapter-side OTel dependency. See
[`guides/wiring_telemetry.md`](guides/wiring_telemetry.md).

### Opt-in migration helpers

Enum-backed CHECK constraints:

```elixir
import XqliteEcto3.Migration

create table(:users) do
  add :status, :string
end

create enum_check(:users, :status, [:active, :archived, :suspended])
```

Array-shape CHECK for JSON-TEXT arrays (paired with `XqliteEcto3.Types.Array`):

```elixir
import XqliteEcto3.Migration

create table(:posts) do
  add :tags, :string
end

create array_check(:posts, :tags)
```

Each helper returns the whole constraint: the table, the name and the CHECK expression. The name is `<column>_enum_check` or `<column>_array_check`; the `:name` option sets another one. Any other CHECK goes through `constraint/3`: `create constraint(:products, :price_positive, check: "price > 0")`. Declare the constraint's name in the changeset to turn a violation into a changeset error: `check_constraint(:status, name: :status_enum_check)`.

`create constraint` also works on a table that already holds rows. SQLite checks each of them and rejects the constraint when one fails the check. A column that the check uses cannot be removed until `drop constraint` has removed the constraint.

`MODIFY COLUMN` via table rebuild (opt-in, at-your-own-cost for large tables):

```elixir
# config/config.exs
import Config

config :my_app, MyApp.Repo, support_alter_via_table_rebuild: true

# migration
alter table(:users) do
  modify :name, :text, null: true
  add :locale, :string, default: "en"
  remove :legacy_id, :integer
end
```

All changes in one `alter` block batch into a single rebuild — not N rebuilds for N columns. The primary key (single-column and composite), foreign keys, and UNIQUE constraints are reconstructed from SQLite's structural pragmas, so they survive the rebuild (with their `ON DELETE`/`ON UPDATE` actions), alongside indexes, triggers, and AUTOINCREMENT sequences. What a structural rebuild cannot carry — `CHECK` constraints, `COLLATE` clauses, generated columns, `DEFERRABLE` foreign keys, `ON CONFLICT` clauses, and the `WITHOUT ROWID` / `STRICT` table options — makes the rebuild **refuse loudly** rather than silently drop it; do that column change by hand with `execute/1`, recreating the full table so nothing is lost. A column created or added with `collation:` writes a `COLLATE` clause, so no `modify` works on its table afterwards. A `modify` cannot set a collation, and an `add` that sets one needs an `alter` block without a `modify`: both raise before anything changes. One caveat: if another, *populated* table references the rebuilt table with an `ON DELETE CASCADE`/`SET NULL`/`SET DEFAULT` action, the rebuild **refuses loudly** — dropping the old table would fire that action on the referencing rows, silently deleting or mutating them. Empty those referencing rows first, or make the change by hand. Empty referencing tables are fine. A `NO ACTION`/`RESTRICT` reference does not stop the rebuild: the dance defers foreign-key checks, and the rebuilt table satisfies them at the end. A view over the rebuilt table — or a trigger on *another* table that names it — also refuses up front (the dance's final RENAME would otherwise fail mid-way); drop the dependents, migrate, recreate them. Leaving the table with no primary key at all — removing every member of it in one `alter`, or taking the key off every member with `modify ..., primary_key: false` — refuses too; a rebuild never silently strips a table's key. Narrowing a composite key to the members the block leaves keyed is allowed (it only tightens uniqueness), whichever of the two ways the others go. Moving the key works the same way: de-key or remove every current member in that same block and grant `primary_key: true` to another column. Granting `primary_key: true` while any current key member is still keyed refuses — SQLite gives a table one primary key, and the two keys cannot both be written. Tables *created* without a primary key (`primary_key: false`) are unaffected; a deliberately keyless conversion belongs in `execute/1`. The dance needs a transaction: a normal migration provides one, and under `@disable_ddl_transaction true` (or any caller without an open transaction) the rebuild opens its own and rolls it back on any mid-dance failure.

### DELETE with JOIN

```elixir
from(c in Comment, join: u in User, on: u.id == c.author_id, where: is_nil(c.post_id))
|> MyApp.Repo.delete_all()
```

Generates `DELETE FROM comments WHERE id IN (SELECT c0.id FROM comments AS c0 INNER JOIN users AS u1 ON u1.id = c0.author_id WHERE c0.post_id IS NULL)`. Conservative: any query shape we cannot safely rewrite raises a structured `Ecto.QueryError` — no best-effort guessing. The rewrite finds the rows by their primary key, so a row whose key is `NULL` (SQLite allows that in a key that is not an `INTEGER PRIMARY KEY`) is not deleted.

### UPDATE with JOIN

`Repo.update_all` with inner and cross joins becomes `UPDATE ... FROM` and writes exactly the rows the same query selects. A left, right, full or lateral join raises `Ecto.QueryError` and writes nothing.

### Custom types

All live under `XqliteEcto3.Types.*`:

- **`UUID`** — parameterized `:storage` (`:string` TEXT | `:binary` BLOB), defaulting to `:string` per field. It does not read `config :xqlite_ecto3, :binary_id_storage`; that setting governs `:binary_id` and `Ecto.UUID` fields.
- **`Instant`** — point-in-time as int64 ns from Unix epoch. Reads back the integer nanosecond count it stored; `XqliteEcto3.Types.Instant.to_datetime/1` converts one for display. Range 1677-09-21 to 2262-04-11.
- **`Duration`** — absolute span as int64 ns. Rejects calendar-`Duration` with non-zero year/month/week.
- **`TimestampTZ`** — timezone-aware `DateTime`.
- **`Array`** — JSON-TEXT list with optional `:element` typing (`:any`, `:string`, `:integer`, `:float`, `:boolean`).
- **`ExactDecimal`** — arbitrary-precision decimal over a `:string`/TEXT column, stored as plain digits with every digit and the written scale kept. Binds as text, so no float is ever on the path — the opt-in exact alternative to `:decimal`, whose numeric binding stops at ~15 significant digits. Its one limit is on the width of the written-out form: at most 6178 digit characters, `Decimal`'s own default print limit, so every value a plain `:decimal` field accepts still goes in while `"1E+8000000"` is refused instead of writing eight million bytes. The trade: SQL ordering, ranges and equality on that column are textual, not numeric.

UUIDs are hexadecimal, so the same value can be written in upper case, lower case or a mix, and the three UUID paths treat that differently:

- `XqliteEcto3.Types.UUID` lower-cases on the way in, so both the stored text and every read are lower case.
- `Ecto.UUID` stores the text exactly as written and lower-cases on the way out, so an upper-case write reads back lower case.
- `:binary_id` over `:string` storage passes a UUID *string* through untouched in both directions, so mixed case survives byte for byte. Sixteen raw bytes are read as a UUID, not as opaque bytes: going in they become the dashed lower-case text in either storage mode, and only a `:binary`-mode column expands them again on the way out.

The last one matters when you compare in SQL: `=` on a TEXT column is case-sensitive, so two spellings of one UUID are two different values to SQLite. Write UUIDs in one case, or use `XqliteEcto3.Types.UUID`, which settles the case for you.

Sixteen stored bytes in a UUID column are read as a UUID whatever they were — the byte count alone decides it, for `Ecto.UUID`, for `:binary_id` under `:binary` storage and for `XqliteEcto3.Types.UUID` under both its storage modes. A 16-character text that is not a UUID (`"sixteen  bytes!!"`) therefore comes back as the dashed form of those bytes, with no error anywhere. Keep 16-character identifiers that are not UUIDs in a `:string` field, where nothing expands them.

#### One storage class per UUID column

Under `:binary` storage every UUID kind — `:binary_id`, `Ecto.UUID` and `XqliteEcto3.Types.UUID` — is written as a 16-byte BLOB, whatever the bytes are. That matters because a plain binary parameter is stored as TEXT when its bytes happen to be valid UTF-8, which about one UUID in fourteen thousand is: such a column would hold two storage classes, and SQLite sorts every TEXT value before every BLOB one and never compares the two equal, so a UNIQUE column would accept the same UUID twice and a lookup by id would miss the row. The BLOB form is also about 45% smaller per row than the 36-character text (measured over 50 000 rows: 45.9% for a plain column, 45.4% for a primary key).

A column written before this — where an `Ecto.UUID` field under `:binary` stored the 36-character text — is converted once, per column. First count the rows the conversion will not touch, so you know what stays behind:

```sql
SELECT count(*) FROM t WHERE typeof(c) = 'text' AND NOT
  (length(c) = 36 AND length(replace(c, '-', '')) = 32
   AND unhex(replace(c, '-', '')) IS NOT NULL);
```

Then convert the rest. The `WHERE` clause is the exact complement of the count above, so a row that is not a dashed 32-hex-digit UUID text is left exactly as it is:

```sql
UPDATE t SET c = unhex(replace(c, '-', ''))
  WHERE typeof(c) = 'text' AND length(c) = 36
  AND length(replace(c, '-', '')) = 32
  AND unhex(replace(c, '-', '')) IS NOT NULL;
```

`unhex` needs SQLite 3.41 or newer; the bundled build is 3.55.0.

### SQLite-specific extras via xqlite

Features like the session extension, incremental blob I/O, online backup with progress, `sqlite3_serialize`/`deserialize`, extension loading, and structured schema introspection live at the xqlite layer — none have Ecto-level equivalents. `XqliteEcto3.with_xqlite/3` bridges the two worlds: it checks a connection out of your repo's pool and hands your callback the raw `XqliteNIF` handle, so the whole xqlite toolbox runs against the same database with no out-of-band second connection:

```elixir
XqliteEcto3.with_xqlite(MyApp.Repo, fn conn ->
  Xqlite.backup(conn, "/backups/app.db")
end)
```

The handle is valid only inside the callback — see the function docs for the exact contract.

Built on the same bridge: `XqliteEcto3.explain_analyze(Repo, queryable)` runs a queryable under SQLite's real execution counters and returns the structured per-scan report (loops, rows visited, statement counters, wall time) — pass `wrap_in_transaction: true` to roll write operations back afterwards.

## FAQ

**Is it production-ready?**
I use it in my own projects. The test coverage is extensive — the shared Ecto integration suites plus the adapter's own suites. That said, it's pre-v0.1.0; the public API may shift. Report anything surprising on GitHub or ElixirForum.

**What SQLite version ships?**
Whatever xqlite ships (currently 3.55.0). `Xqlite.sqlite_version/0` if you need to check at runtime.

**Does it support Phoenix?**
Yes, as any Ecto adapter does. There is no `--database xqlite_ecto3` shortcut in `mix phx.new` yet — add the dep manually and configure the repo per the install steps above.

**Concurrency?**
SQLite is single-writer per database file. The adapter runs a standard DBConnection pool (Ecto's default `pool_size` is 10) against a single file in WAL mode. Readers are parallel; writers serialize. For high sustained writes, SQLite is the wrong tool and no adapter can change that. Working patterns are in "Living with a single writer" under Design notes.

**Can I use both xqlite_ecto3 and ecto_sqlite3 in the same app?**
Technically yes — they target different Repo modules with different `:adapter`. But don't. Pick one. Mixing is a footgun for schema migrations and types.

## Known limitations

Permanent SQLite constraints (not adapter choices):

- Single-writer per database file — WAL mode relaxes this for readers only
- No schemas/namespaces (`@schema_prefix` is excluded; `ATTACH DATABASE` workaround not wired up)
- No `FOR UPDATE` row-level locks
- No user/role/GRANT system — file permissions are the only access gate
- Foreign-key violation errors do not carry the FK name (`SQLITE_CONSTRAINT_FOREIGNKEY` has no name field) — after a violation the adapter recovers table/columns/rowid and a convention-synthesized name (see Rich FK diagnostics under Features)
- `ON DELETE SET NULL` / `SET DEFAULT` always apply to every column of the foreign key — there is no PostgreSQL-15-style per-column list (`ON DELETE SET NULL (col)`). Workarounds: split the relationship into separate single-column foreign keys, or create an `AFTER DELETE` trigger on the parent (via `execute/2` in a migration) that nulls exactly the columns you need
- `ALTER TABLE` cannot modify primary keys or foreign keys in-place (rebuild required), and the rebuild does not repoint references either
- SQLite's `strftime %f` is millisecond-precision; microsecond-exact datetime arithmetic rounds
- No materialized views. `CREATE VIEW` is always virtual. You should materialize by hand into a real table, manually e.g. `CREATE TABLE ... AS SELECT`.
- No table partitioning. Heavy SQLite users emulate this by multiple database files (tenants, time windows) with separate repos or via `ATTACH`.
- No built-in network access or replication — SQLite is embedded by design; the ecosystem uses Litestream (streaming backup), LiteFS (read replicas), and libSQL/Turso (server-mode SQLite), all of which sit below or beside the adapter and need nothing from it

- Deep SQL fails with an error. SQL that is deep enough can end the whole VM, so xqlite opens every connection with four of SQLite's limits lowered. A query past one raises `%XqliteEcto3.Error{type: :sqlite_failure, details: %{code: 1}}`, and the connection stays usable. What meets them first:

  - a `where` of about 200 conditions joined with `or` or `and` (`:expr_depth`, 200). An `in` with a long list is one condition.
  - a query that combines more than 120 selects with `union`, `union_all`, `except` or `intersect` (`:compound_select`, 120). An inner combination with another operator counts as one, and has 120 of its own.
  - a `like` pattern above 2000 bytes (`:like_pattern_length`, 2000)
  - `on_delete: :delete_all` on a table that refers to itself, such as a tree of comments: a delete that cascades through 100 or more levels of rows (`:trigger_depth`, 100)

  To raise a limit, set it in the repo configuration, as in `limits: [trigger_depth: 1000]`. A database file with a deeper stored definition, such as a `CHECK` of 200 conditions, fails the connect with `type: :cannot_execute_pragma` and `code: 11` in `details` until you do. A higher limit lets SQL use more of the stack SQLite runs on, and SQL that overflows it ends the VM: read "Limits" in xqlite's [Known limitations](https://hexdocs.pm/xqlite/known_limitations.html) guide first.

- xqlite runs SQLite on a large stack of its own: 256 MB of address space for each of the VM's dirty I/O threads (10 by default), taken when a thread first needs it. Where the operating system refuses that, for example under a limit on the memory of the process, the call fails with `type: :cannot_allocate_stack` and the system's own error number in `details.os_code`. In a busy pool this looks random, because each call runs on whichever thread is free. A connect that meets it fails and the pool tries again; a commit or a rollback that meets it drops its connection. A write that returns 500 or more rows fetches them in several calls, so it can end in this error although it ran: outside a transaction it stays, inside one a rollback undoes it. An immediate retry of a query rarely helps. Give the process more memory, or start the VM with fewer of these threads (`+SDio`); the option `:limits` does not change this.

- A stored view or trigger cannot call every function. xqlite opens every connection with SQLite's setting `trusted_schema` off, because a database file you did not write could otherwise end the VM. In views, triggers, `CHECK`s, defaults, generated columns and indexes SQLite then refuses the full-text `MATCH`, `bm25`, `highlight` and `snippet`, PRAGMA functions such as `pragma_table_info`, and the functions of an extension you load, unless the extension marks them as safe. The statement raises `%XqliteEcto3.Error{type: :sqlite_failure}` with a message such as `unsafe use of MATCH()`. A database file whose stored `CHECK` calls such a built-in function, `rtreecheck` for example, already fails a read-write connect, with `type: :cannot_execute_pragma` and `code: 11` in `details`. In the queries you send, all of them work. For a search inside a view, write `FROM docs('word')` instead of `FROM docs WHERE docs MATCH 'word'`: FTS5 takes both, and the first is not refused. For the other functions, an extension's included, set `trusted_schema: true` in the repo configuration if you trust the schema of the database; every pooled connection then has the setting on. xqlite's [Gotchas](https://hexdocs.pm/xqlite/gotchas.html) guide has more.

- A `:decimal` field over a column that was declared `REAL` (or `FLOAT`/`DOUBLE`) by something other than this adapter loses digits past 2^53: SQLite converts the value to a float64 on the way in, and the adapter's precision guard checks the value, not the column. The adapter's own migrations never create such a column — `:decimal` becomes `DECIMAL` and every float-flavored type becomes `NUMERIC`, both of which keep a whole number exact. This bites only on a legacy database or a hand-written `CREATE TABLE`; declare the column `NUMERIC` (or `DECIMAL`) to fix it.

- `/` on a `:float` or `:decimal` field drops the fraction when both sides are whole numbers: `p.score / 2` answers `2` for a stored 5.0 and `2.75` for a stored 5.5, where PostgreSQL answers 2.5 and 2.75. SQLite stores a whole value in a `NUMERIC` or `DECIMAL` column as an integer, and it divides two integers as integers. The same happens in `p.score / p.other`, `p.price / ^Decimal.new(2)`, `1 / p.score`, `sum(p.score) / 2` and `max(p.score) / 2`. `+`, `-`, `*`, comparisons, `avg` and `sum` give the right number. To divide as PostgreSQL does, cast one side to `:float` before the division: `type(p.score, :float) / 2`. A cast to `:decimal`, or a cast of the finished quotient such as `type(p.score / p.other, :float)`, does not bring the fraction back.

- A chain that mixes `union`, `union_all` or `except` with `intersect`, such as `a |> union(^b) |> intersect(^c)`, is evaluated left to right, as SQLite does, where PostgreSQL binds `intersect` first; wrap the part that must go first in its own combined operand, as in `union(a, ^intersect(b, ^c))`.

- Datetimes are stored in SQLite's own text form — `YYYY-MM-DD HH:MM:SS[.ffffff]`, space separator, no trailing `Z` — so values written by `CURRENT_TIMESTAMP`/`datetime()` and values written by the adapter order and range-filter correctly in one column, and both load. A non-UTC `DateTime` handed to the raw-SQL path is shifted to UTC before storage (typed fields already arrive normalized from Ecto). `datetime_add`, `ago`, and `from_now` compute their comparand in the same form with six fractional digits, so strict comparisons are exact against either precision; an exact-equality boundary against a second-precision column is not (its stored text has no fractional digits), and the custom `TimestampTZ` type keeps its own offset-carrying ISO-8601 form, which interval arithmetic does not target. Databases written by versions before this form (or by tools writing ISO-8601 `T`/`Z` text) still load; to restore instant ordering against such rows, normalize once per column: `UPDATE t SET at = replace(replace(at, 'T', ' '), 'Z', '')` (skip `TimestampTZ` columns — their stored offset is their contract, though the rewrite is value-preserving there too). The stored text carries a four-digit year, so a `Date`, `NaiveDateTime` or `DateTime` outside years -9999 to 9999 is refused at the binding boundary with `XqliteEcto3.UnencodableParameterError` (`reason: :year_out_of_range`) and nothing is written. Ordinary arithmetic reaches those years — `DateTime.add(now, 3_000_000, :day)` and `Date.add(~D[2026-09-17], -5_000_000)` both do — and a row written with a five-digit year made every later read of the table raise. A row already written that way can only be reached by binding the stored text yourself: `DELETE FROM t WHERE at = ?` with `"10000-06-07 01:02:03"`.

- The TEXT-affinity mirror image of the same trap: a `:decimal` field over a `:string`/`TEXT` column silently stores SQLite's float-to-text rendering of the value — roughly one accepted decimal in ten comes back as a slightly different number, with no error anywhere. A `:decimal` field cannot be made exact by changing only the column. Three related facts about `:decimal`: the `precision:`/`scale:` migration options are carried into the DDL for documentation value only — SQLite ignores them and the exactness guard's limit is float64's, not the declared one; SQLite's `sum`/`avg` silently treat non-numeric stored values (a foreign writer's BLOB or text) as 0; and a non-numeric stored value under a `:decimal` field fails the load with Ecto's typed error naming the field and value rather than loading garbage, while numeric text of any width — a number a foreign writer put in the column, past the 34 significant digits and the 6144 exponent `Decimal` parses by default — loads as the number written. One value cannot survive at all: a `Decimal` negative zero binds as the integer `0`, and an INTEGER has no negative zero, so it loads back positive — the two compare equal, only the struct's `sign` field differs. The fix for exact arbitrary-precision digits is the `XqliteEcto3.Types.ExactDecimal` field type over that same `:string`/TEXT column: it binds the number as text with every digit kept, so nothing is rendered through a float — at the cost of textual, not numeric, ordering and comparison on the column, and of a 6178-digit-character ceiling on the written-out form.

- A datetime struct inside a `:map` field or an `{:array, :map}` field is written into the JSON as ISO 8601 text — `2026-09-17T01:02:03.456789Z`, with a `T` and a `Z`, not the space-separated form a datetime column gets — and reads back as a plain string: a `:map` field has no per-value type to load it through. `%DateTime{}`, `%NaiveDateTime{}`, `%Date{}` and `%Time{}` all behave this way, at any nesting depth. Use an embedded schema where you need the struct back — all four kinds load as structs there. The four-digit-year rule of the datetime bullet above applies inside JSON too: a year outside -9999 to 9999 is refused with `XqliteEcto3.UnencodableParameterError` (`reason: :year_out_of_range`) and nothing is written.

- A `%Decimal{}` inside a `:map` field or an `{:array, :decimal}` field goes through the same precision guard as a bare one, and is written into the JSON as a number rather than a quoted string. A value the guard refuses is refused there too, with the same `XqliteEcto3.DecimalPrecisionError`. Under `{:array, :decimal}` each element loads back as a `Decimal`; under a plain `:map` field there is no per-value type to load through, so the numbers come back as Elixir integers and floats. The opt-in `XqliteEcto3.Types.Array` and `XqliteEcto3.Types.ExactDecimal` build their own JSON and text and are deliberately outside this guard.

- A migration type the adapter does not recognize passes through to SQLite as written, and SQLite gives any spelling with no recognizable type marker (none of `INT`/`CHAR`/`CLOB`/`TEXT`/`BLOB`/`REAL`/`FLOA`/`DOUB` in it) NUMERIC affinity — which rewrites numeric-looking text on the way in: `"007"` written into a `MONEY` or `BIT` column is stored as the integer `7`, leading zeros gone, with no error. Spellings whose meaning the adapter knows are exempt: `:json`/`:jsonb`/`:xml`/`:inet`/`:cidr`/`:macaddr`/`:tsvector` become `TEXT`, `:bytea` becomes `BLOB`, and every float-flavored spelling becomes `NUMERIC` per the rule above. For any other DB-specific spelling (`:money`, `:bit`, `:enum`, `:year`, ...), either accept the NUMERIC coercion or declare the column with a type SQLite understands.

- `mode: :savepoint` on a single operation — `Repo.insert(changeset, mode: :savepoint)` — is accepted and ignored. Ecto documents it as a way to keep one failed statement from poisoning an open transaction, which is a PostgreSQL-specific problem: after a constraint error PostgreSQL refuses every further statement until rollback. SQLite has no such state — a failed statement undoes only itself and the transaction stays usable, so the wrap would change nothing; and on a column declared `UNIQUE ON CONFLICT ROLLBACK` SQLite discards the whole transaction, open savepoints included, so a savepoint cannot help there either. `Repo.transaction(fun, mode: :savepoint)` (a real nested transaction) is honoured when an enclosing transaction is open; at top level it is refused, because a lone SAVEPOINT would run the transaction `:deferred` and silently discard `default_transaction_mode`. One genuinely different case: a multi-row `Repo.insert_all` into a table declared `ON CONFLICT FAIL` keeps the rows written before the conflict — wrap the call in a plain `Repo.transaction/2` and let the failure roll it back if you need those undone.

- `alter table ... add` follows SQLite's own `ADD COLUMN` rule, which SQLite applies only once the table has rows: on an **empty** table every add succeeds, and on a **populated** one SQLite refuses a `null: false` column that carries no non-NULL constant default ("Cannot add a NOT NULL column with default value NULL"), so that migration can pass in dev/CI against a fresh database and fail in production. `timestamps()` inside an `alter table` block is the shape most people meet this through: it asks for `null: false` with no default. The other half of SQLite's rule — a default it does not read as a literal — is row-count dependent in the same way, so the adapter takes it out of SQLite's hands: an `add` whose `default:` is a `{:fragment, "..."}` is refused before the statement runs, empty table or not, with `XqliteEcto3.RebuildRefusedError` and reason `:non_constant_default_add`. Plain defaults — numbers, strings, booleans, and the adapter's JSON text defaults for maps/lists — are added either way; write a datetime constant in the form the adapter stores (`"2000-01-01 00:00:00"`, space separator, no trailing `Z`, per the datetime bullet above), or it will sort wrong against the values the adapter writes. Workaround when no constant fits: add the column nullable, backfill it with `execute/1`, then tighten it with `modify` under `support_alter_via_table_rebuild: true` (that path rewrites the table, so it reports `"NOT NULL constraint failed: ..."` instead if a row is still NULL) — and set the default there too if future rows need one. A `{:fragment, "..."}` default does work in that same rebuild block: put the `add` and a `modify` together and the fragment is evaluated for every row.

- `conflict_target: [:col]` renders as a bare column list, which SQLite matches only against a UNIQUE constraint or a plain unique index over exactly those columns. Against a **partial** index (`create index(:items, [:sku], unique: true, where: "active = 1")`) or an **expression** index, SQLite rejects the statement with `ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint`. Repeat the index's own definition instead — `conflict_target: {:unsafe_fragment, "(sku) WHERE active = 1"}` — with the columns in parentheses and the `WHERE` clause spelled exactly as the migration declared them. The fragment is passed through untouched, so build it from literals, never from user input.

- An **unnamed** `CHECK` constraint has no name for `check_constraint/3` to catch. `create constraint` always gives a CHECK its name, so an unnamed one comes only from a table created with raw SQL. SQLite puts the constraint's own expression text where the name goes when a violation is reported, so what comes back for `CHECK (price > 0)` is `"price > 0"`, and `Repo.insert/2` raises `Ecto.ConstraintError` unless the changeset declares exactly that text as the name. Name every CHECK you intend to convert into a changeset error — `create constraint(:products, :price_positive, check: "price > 0")`, or `CONSTRAINT price_positive CHECK (price > 0)` in raw SQL — and declare that same name in `check_constraint/3`.

- `mix ecto.dump` shells out to the `sqlite3` command-line program (its `.dump` command); the bundled SQLite library does not include that program, so install it separately where you run the task. Without it the task stops with a structured `{:missing_executable, "sqlite3"}` error. With `trusted_schema: true` in the repo configuration, the task turns that setting on in the program too. `mix ecto.load` needs nothing extra — it reads the dump file and runs it in-process.

- A raw `COMMIT`, `END` or `ROLLBACK` in an `Ecto.Adapters.SQL.Sandbox` test ends the sandbox's own transaction: everything the test wrote before that statement is committed to the database file for real, and the next test sees those rows. This holds for every Ecto adapter — the sandbox is a transaction like any other, and a statement in the test body can end it. Ecto has a diagnostic for exactly this case ("the sandbox transaction was already committed/rolled back"), and the adapter hands Ecto the transaction status that triggers it, but it is raised inside the sandbox's ownership process: it reaches you as a crash log, not as a failed assertion, and `Sandbox.checkin/1` still returns `:ok`. Nothing at check-in can undo the writes — undo them yourself, or keep transaction control out of the test body.

  That statement also ends every savepoint the sandbox opened, so a `Repo.transaction/2` around it cannot close the savepoint it opened. The adapter names that instead of letting SQLite refuse a savepoint it cannot find: with no transaction left, the close raises `%XqliteEcto3.Error{type: :savepoint_without_transaction}`; with a raw `BEGIN` after the raw `COMMIT`, so that a transaction is open again but the savepoints are not, it raises `type: :savepoint_counter_underflow`. Both drop that connection — its savepoint state is gone underneath the adapter — and the pool serves the next query on a replacement. One case stays SQLite's own `type: :sqlite_failure`: a raw `RELEASE` or `ROLLBACK TO` that removes savepoints while leaving the transaction open, which no side-effect-free read can detect.

Currently tracked gaps (see `test/test_helper.exs` for the exact exclusion list):

- Untyped boolean JSON extraction — `select: o.meta["enabled"]` returns SQLite's storage-faithful `1`/`0`, not `true`/`false` (no boolean storage class, no JSON wire typing; PostgreSQL/MySQL pass via protocol-level typing). Sanctioned fix: `select: type(o.meta["enabled"], :boolean)`. WHERE comparisons and dynamic path segments (`o.meta[o.label][o.idx]`) work fully.
- Primary-key and foreign-key changes the rebuild refuses — a `modify` carrying `references(...)` stops up front, because the rebuild reconstructs foreign keys from the stored schema and cannot merge a new or repointed one in; an `add` of a PRIMARY KEY column is SQLite's own refusal, no rebuild involved.
- A bitstring column default — a bitstring is not a value SQLite can hold as a default, so a migration declaring one is refused before SQLite is involved. Plain and `size:` bitstring columns do build, and a bitstring parameter is refused too.
- The `:duration` type — a `%Duration{}` parameter has no encoder here and is refused. A `DURATION` column itself builds, and `fields:`/`precision:` leave no trace in the schema.

Two more exclusions are deliberate decisions rather than gaps to close: two concurrent transactions from separate processes need a pool of at least 2 and `default_transaction_mode: :deferred`, and the suite keeps a pool of 1 with `:immediate` on purpose; and a `:binary_id` is stored as 36-character TEXT by default, where the shared suite expects the sixteen raw bytes PostgreSQL stores.

## Design notes

### Loose schemas, tight guardrails — by request

Ecto users migrating from PostgreSQL expect `:not_null`, `CHECK`, UNIQUE indexes, and well-typed columns to work. They do. But SQLite's flexibility lets you do things PostgreSQL wouldn't — and some of those things are traps. XqliteEcto3's stance: do not auto-add CHECK constraints for `Ecto.Enum` fields, do not auto-reject non-matching types, do not silently rebuild tables. Every "help the user avoid this foot-gun" option exists as a function call in a migration or a flag in the repo config — never an ambient behavior.

### Structured errors over regex

SQLite's error messages are the canonical string-based format. Most Ecto adapters grep those strings to classify constraint failures. This adapter never does. Extended error codes (SQLITE_CONSTRAINT_UNIQUE etc.) + PRAGMA cross-references produce structured atoms and details in Rust at the xqlite layer; xqlite_ecto3 consumes those and maps to `Ecto.Changeset.*_constraint/3` calls without string work.

The one exception is named CHECK constraints, where the name is only present in SQLite's error text and no PRAGMA exposes it. Parsing happens once, in Rust, at the NIF boundary — never in Elixir. An unnamed CHECK has no name to find there: SQLite writes the constraint's expression text in the same place, so that expression is what comes back (see Known limitations).

### Living with a single writer

SQLite serializes writers per database file; a pool cannot change that — it only decides where the contention shows up. Patterns that work, in the order to try them:

- **Batch writes.** One transaction carrying 500 inserts beats 500 transactions each holding the write lock for one insert — `Repo.insert_all/3`, or `Repo.transaction/2` around a loop. `default_transaction_mode: :immediate` (the default) takes the write lock up front, so queued batches wait cleanly instead of deadlocking on a mid-transaction lock upgrade.
- **Retry with backoff.** For bursty writes, let `busy_timeout` absorb short waits (repo config or URL parameter), and treat `%XqliteEcto3.Error{type: :database_busy}` as retryable the way its `details.retry` says: `:call`, the wait gave up and nothing of the call remains, so run it again; `:transaction`, roll the transaction back and run it again, which a transaction in the default `:immediate` mode never meets; `:none`, SQLite rolled back a write that had already handed back rows. No message parsing is needed, and a busy transaction start keeps its pooled connection, so a retry costs no reconnect. `type: :database_locked` is a table lock of the connection itself, such as a `DROP TABLE` while a stream still reads that table, and is never waited for.
- **Queue writes in the caller.** Under sustained pressure, funnel writes through a single process (GenServer, queue) per database and let the pool serve reads. WAL readers are parallel, so reads scale in the pool; a second read-only repo on the same file (`mode: :readonly`) makes the read/write split explicit.
- **Measure instead of guessing.** `Xqlite.register_busy_observer/3` forwards a `{:xqlite_busy, %{retries: retries, elapsed_ms: elapsed_ms, tag: tag}}` message per contention event; `XqliteNIF.txn_state/2` answers "does this connection hold a write transaction right now"; `Xqlite.wal_checkpoint/3` and the WAL hook expose checkpoint pressure. All of it bridges into `:telemetry` if you want dashboards. Registering an observer changes nothing about the wait: xqlite holds SQLite's single busy slot from the open on, so `PRAGMA busy_timeout` read through SQL reports 0 on every connection — the same read-back caveat `wal_autocheckpoint` has — and `Xqlite.get_busy_timeout/1` reads the real wait. Change that wait with `Xqlite.put_busy_timeout/2`, or with `PRAGMA busy_timeout = N` through `Repo.query/3`, which does the same. A raw `XqliteNIF` call on the handle never waits for a lock; `XqliteEcto3.with_xqlite/3` documents the rest.

Shutdown needs no ceremony: when the pool drains, cached statements are finalized eagerly on each disconnect, and the last connection to close checkpoints the WAL and removes the sidecar files (test-pinned behavior).

If sustained write volume outgrows all of this, that is SQLite's honest ceiling — reach for a client/server database.

### First-boot WAL noise on a fresh database

The adapter opens every pooled connection in WAL mode, so on a database file that is not yet in WAL mode — a brand-new file, or an existing one in a rollback-journal mode — the first connections each run `PRAGMA journal_mode = wal`, a write that needs a brief exclusive lock. No other writer is needed for those switches to collide: two pool members racing each other is enough. The loser waits for the lock as `busy_timeout` says and goes through once the winner is done; every later boot finds WAL already in the file and never writes it. A lock held for longer than `busy_timeout` (another process converting the same file, say) fails the connect with `%XqliteEcto3.Error{type: :database_busy}`, and DBConnection's own backoff takes over. If you want the switch to never happen at boot at all, run migrations before starting the pool, or pre-create the database with WAL already set (what the test suite does).

### Migration rebuild is opt-in

SQLite cannot `ALTER TABLE MODIFY COLUMN`. The canonical workaround is a 12-step rebuild: `PRAGMA defer_foreign_keys`, create new table, `INSERT ... SELECT`, drop old, rename, re-create every index/trigger/view, restore `AUTOINCREMENT` sequence, `PRAGMA foreign_key_check`. This is expensive on large tables (full rewrite + re-index). We do not do it unless you explicitly set `support_alter_via_table_rebuild: true`. If the flag is off and your migration contains a `:modify`, we raise with a clear pointer to the flag — no silent "can't do that, skipping".

Every refusal on this path raises `XqliteEcto3.RebuildRefusedError`, before any destructive step. Beside the full explanation in its `message`, it carries `reason` — an atom naming the check that refused, such as `:rebuild_not_enabled`, `:unpreservable_construct`, `:dependents_exist`, `:primary_key_removed` or `:affinity_rewrite` — plus `table`, `construct`, `column`, `violations` (the `PRAGMA foreign_key_check` rows, when that is what refused) and `details` for the rest, so a migration tool can tell one refusal from another without reading prose.

The rebuild reconstructs everything SQLite exposes structurally: columns, the primary key (via `PRAGMA table_info` — single-column keys stay inline, composite keys become a table-level clause in declared order), foreign keys (via `PRAGMA foreign_key_list` — composite keys, `ON DELETE`/`ON UPDATE` actions, and implicit-primary-key references all reproduced), UNIQUE constraints (via `PRAGMA index_list`), standalone indexes, and triggers — TEMP triggers on the table included, re-created into the temp database they came from. A self-referencing foreign key is reconstructed against the transient rebuild table so the drop cannot cascade into the freshly-copied rows; the rename then restores the final name. What lives only in the original `CREATE TABLE` text or carries detail no pragma exposes — `CHECK` constraints, `COLLATE` clauses, generated columns, `DEFERRABLE` foreign keys, `ON CONFLICT` clauses, and the `WITHOUT ROWID` / `STRICT` table options — makes a `:modify` raise loudly rather than silently dropping it. A column created or added with `collation:` writes a `COLLATE` clause, so no `:modify` works on its table afterwards. A `:modify` cannot set a collation, and an `:add` that sets one needs an `alter` block without a `:modify`: both raise before anything changes. The same loud refusal covers a view over the table — TEMP views included — or a trigger on *another* table that names it: since SQLite 3.25 the dance's final rename re-parses every view and trigger, and one still naming the just-dropped table would kill the rebuild mid-way. Drop the dependents first, migrate, then recreate them. Recreate the refused tables by hand with `execute/1` where you control the full schema. `modify` itself merges the options you pass over the column's existing declaration — an aspect you don't mention (`NOT NULL`, a `DEFAULT`, `PRIMARY KEY`, `AUTOINCREMENT`) is preserved, matching Ecto's documented `modify/3` contract. Three type-rendering details: a column you `modify` (or `add`) is re-rendered through the adapter's type mapping, so a no-op-looking `modify :x, :real` changes that column's declared type to `NUMERIC` (per the float-family rule above) while untouched columns carry their stored type text verbatim (a stored spelling SQLite could not re-read bare — a reserved word, a hyphen — is re-emitted as a quoted identifier, same affinity); a column declared with no type at all comes back declared `BLOB` — same affinity, stored values untouched, only the schema text changes; and when a `modify` would move a **populated** column to a different affinity, the rebuild refuses before touching anything if the copy would rewrite any stored value — toward a numeric affinity that rewrite loses bytes (`'007'` becomes the integer `7`, a 20-digit decimal rounds through float64), toward `TEXT` it stringifies numeric storage classes and silently changes `ORDER BY` and range filters. Values that convert exactly migrate freely; for the rest, convert the data first with `execute/1`. One pre-flight hole is deliberate, matching SQLite's own `DROP COLUMN`: a trigger that depends on a removed column *without naming it* (`SELECT *`, late-bound column lists) passes the scan on both engines and leaves later writes failing loudly — name columns explicitly in trigger bodies.

One structural limitation shapes how a *referenced* table rebuilds: the dance runs inside the migration transaction, where SQLite makes `PRAGMA foreign_keys=OFF` a no-op, and `defer_foreign_keys` defers only the enforcement check, not the referential *actions*. So dropping the old table fires the `ON DELETE` action of any other table that references it. Rather than let that happen silently, the rebuild **refuses loudly** when a *populated* table references the rebuilt one with an `ON DELETE CASCADE`/`SET NULL`/`SET DEFAULT` action — naming the referencing table so you can empty its rows first or do the change by hand. Empty referencing tables rebuild fine (the action is a no-op on zero rows), and a `NO ACTION`/`RESTRICT` reference makes the rebuild fail loudly and roll back by SQLite's own rules. Rebuilding the table that *holds* a foreign key (including self-references) is safe. A rebuild of a table whose rows refer to each other 100 or more levels deep with `ON DELETE CASCADE` fails and rolls back until `limits:` raises `:trigger_depth`. The dance itself always runs under a transaction: the migration's own when one is open, or — under `@disable_ddl_transaction true` or any other non-transactional caller — one the rebuild opens itself and rolls back on any mid-dance failure, so a half-finished rebuild can never leave the table dropped.

### DELETE with JOIN refuses best-effort

Most adapters that handle DELETE+JOIN quietly guess at composite PKs, schemaless source tables, or subquery-in-FROM cases. This one raises `Ecto.QueryError` with a structured reason the moment a shape is ambiguous. If your application structure requires a shape we don't handle, opening an issue gets the shape covered explicitly — not approximated.

## Roadmap

Prioritized. Anything not listed is deferred.

Deferred until demand materializes:

- `--database xqlite_ecto3` support in `mix phx.new` (upstream Phoenix PR)
- Mirroring the custom type modules at the xqlite core layer (currently Ecto3-only)

## Contributing

Contributions welcome. Please run `mix verify` locally before submitting — it chains format check, compile `--warnings-as-errors`, Dialyzer, and the full sequential test suite. For dev loops against an unreleased xqlite checkout, export `XQLITE_PATH=../xqlite` (or wherever your xqlite working copy lives). One caveat that mode hides: CI resolves xqlite from Hex, so if your change relies on unreleased xqlite API, verify once with `XQLITE_PATH` unset before pushing — green against your local checkout does not imply green against the released package.

## License

MIT — see [`LICENSE.md`](LICENSE.md).
