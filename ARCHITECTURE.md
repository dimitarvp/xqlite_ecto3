# xqlite_ecto3 architecture

What each file under `lib/` does, the path a call takes through it, the state a
connection keeps, and the facts more than one place depends on. Every claim was
read out of the file it names. Paths are relative to `lib/xqlite_ecto3/`.

## Module map

- `lib/xqlite_ecto3.ex` — the adapter module. `use Ecto.Adapters.SQL` supplies
  most Ecto callbacks; this file adds the storage, structure and migration
  callbacks, the table-rebuild engine, the `loaders/2` / `dumpers/2` /
  `autogenerate/1` overrides, a `__before_compile__/1` that injects a
  `:url`-aware `init/2`, and the helpers `with_xqlite/3`, `txn_state/2`,
  `connection_stats/1`, `explain_analyze/3`, `parse_url/1`, `parse_url!/1`.
- `connection.ex` — `Ecto.Adapters.SQL.Connection`: the SQL generator (`all/2`,
  `update_all/2`, `delete_all/1`, `insert/8`, `expr/3`), DDL rendering
  (`execute_ddl/1`), `to_constraints/2`, `explain_query/4`, and the
  `child_spec/1` that starts the pool; `query_many/4` returns a
  structured refusal.
- `driver.ex` — the `DBConnection` behaviour: `connect/1` with its config
  validators, `checkout/1`, `ping/1`, `disconnect/2`, `handle_status/2`, the
  begin/commit/rollback and declare/fetch/deallocate callbacks,
  `handle_execute/4`, plus the statement cache, the cancel wiring and the
  transaction-state sync. `query.ex` holds `%XqliteEcto3.Query{}` and its
  `DBConnection.Query` implementation, whose `encode/3` converts every
  parameter; `raw_conn.ex` is the sentinel query that hands `with_xqlite/3` and
  `Connection.read_only_transaction/3` the raw xqlite connection reference (the
  latter puts `query_only` back through it, because DBConnection closes a
  connection asked for a query while its transaction rolls back).
  `cancellation.ex` holds
  `spawn_canceller/2`, the process every deadline-bounded call arms before it
  enters a dirty NIF that would block a timer of its own.
- `data_type.ex` — `column_type/2`, `sqlite_affinity/1`, `bare_typename?/1`,
  `json_default/2`, `unsupported_default!/3`; `decimal_precision.ex` —
  `bind_form/1`, `representable?/1`. Between them they define
  `UnsupportedDefaultError`, `UnsupportedTypeError`, `DecimalPrecisionError`.
- `error.ex` — `XqliteEcto3.Error` and the payload structs `Error.Constraint`,
  `Error.SqliteFailure`, `Error.Input`, `Error.FkViolation`; `wrap/1` turns any
  xqlite reason into one. `fk_diagnostics.ex` (`wrap_with_replay/7`,
  `wrap_at_commit/4`) and `unique_index_names.ex` (`resolve/4`) are the
  error-path enrichments.
- `rebuild_verification.ex` — `read/2`, `verify/3`, and the predicates the
  rebuild engine shares with it (`autoincrement_declared?/1`,
  `primary_key_members/1`, `surviving_primary_key_members/2`, the two `CREATE
  TABLE` text scrubbers). Touches no database: `read/2` takes a query function.
- `url.ex`, `url_error.ex` — `parse/1`, `parse!/1` for `sqlite://`,
  `sqlite3://`, `file://` URLs, with a typed parameter allowlist.
  `telemetry.ex` — `enabled?/0` and the two macros that compile away when the
  flag is off; `telemetry/open_telemetry.ex` — `attributes/3` and
  `span_name/2`, a translation to OpenTelemetry's stable database attribute
  names with no OpenTelemetry dependency. `migration.ex` — the opt-in
  `enum_check/4` and `array_check/3`; `uuid_v7.ex` — `generate/0`; `types/` —
  `UUID` (parameterized `:storage`), `Instant`, `Duration`, `TimestampTZ`,
  `Array`, `ExactDecimal` (a decimal as canonical text over a TEXT column);
  `lib/mix/tasks/test_seq.ex` — one OS process per test file.

## Data flows

### 1. A query, from `Repo.all/2` to rows

`Ecto.Adapters.SQL`'s generated `prepare/2`
(`deps/ecto_sql/lib/ecto/adapters/sql.ex:160`) calls `Connection.all/1` and
caches the SQL; generated `execute/5` reaches `Connection.prepare_execute/5`
first time and `Connection.execute/4` after. Both wrap the SQL in a
`%XqliteEcto3.Query{}`; DBConnection then calls `Driver.handle_prepare/3` (it
only stamps a `make_ref()`), `DBConnection.Query.encode/3` (flow 3), and
`Driver.handle_execute/4`.

`run_statement/4` picks one of two paths. With the cache on it prepares or
reuses a statement and steps it in 500-row batches through
`NIF.stmt_multi_step_cancellable/3`; `finish_cached_stmt/4` then concatenates
the batches, reads the column names and computes the changed-row count, and
`pristine_stmt/2` resets the statement for its next use, whatever the run
answered. With `statement_cache_size` at 0 it runs the
uncached one-shot `NIF.query_with_changes_cancellable/4` instead. SQL
`stmt_prepare` refuses, several statements in one call above all, is refused
with that reason on both paths: one call runs one statement, and neither of
them runs.

A column-less result gets `num_rows: changes`, `rows: nil` and a pass through
`sync_after_transaction_control/2`. An integer `:timeout` (default 15 s)
creates a cancel token and spawns a process firing `NIF.cancel_operation/1` at
the deadline (`spawn_canceller/2`) — the dirty NIF blocks the caller, so a
separate process is needed. Every call also carries the connection's own
token, made in `connect/1` and signalled by `disconnect/2`; with `:infinity`
it is the only one (`with_cancel_tokens/3`).

### 2. Streaming, from `Repo.stream/2` to batches

`Connection.stream/4` wraps the SQL in a `%XqliteEcto3.Query{}` and hands it to
`DBConnection.stream/4`, which drives three driver callbacks.
`Driver.handle_declare/4` calls `NIF.stream_open/3`, reads the column names
once with `NIF.stream_get_columns/1`, and stores them on the cursor together
with a batch size taken from `:max_rows` (default 500 when the option is
absent, and every other value passed to the library as written —
`batch_size_from_opts/1`; a batch size must be a positive integer, and one
that is not is refused as `:invalid_batch_size` on the first fetch, never
clamped). A failed
`stream_get_columns` closes the handle before wrapping the error.
`handle_fetch/4` fetches one batch and returns `:cont` with the rows, or
`:halt` with an empty batch when the stream reports `:done`. It reads `:timeout`
from the options DBConnection hands it — the caller's, or the repo's configured
one — the same way `handle_execute/4` does, and `fetch_with_cancel/3` mirrors
`execute_with_cancel/4`: both go through `with_cancel_tokens/3`, which adds a
fresh deadline token per call when `:timeout` is an integer and stops its
canceller either way; the batch runs `NIF.stream_fetch_cancellable/3`. A
deadline's token is spent once, so every batch gets a fresh one and no deadline
carries into the next batch. A cancelled batch answers
`{:error, :operation_cancelled}`, which becomes the same
`%DBConnection.ConnectionError{message: "query timed out"}` the execute path
reports, through `disconnect_if_rolled_back/2`; xqlite has already closed the
stream, and the handle it leaves answers `:done` on a further fetch and `:ok` on
close, so `handle_deallocate/4` runs unchanged.
A cursor over a statement with no result columns is where streamed transaction
control takes effect, so both of those returns carry the same
`sync_after_transaction_control/2` re-read the execute path does.
`handle_deallocate/4` closes the handle.

This path never calls `UniqueIndexNames.resolve/4`: a streamed DML violation
(an `INSERT ... RETURNING` through `Ecto.Adapters.SQL.stream/4`) stays
correctly classified but reports `unique_index_lookup: :not_run`, because no
changeset traverses a stream.

### 3. Parameters in, values out

`DBConnection.Query.encode/3` in `query.ex` maps each parameter by position:
booleans to `1`/`0`; `NaiveDateTime` and `DateTime` to SQLite's own datetime
text via `sqlite_datetime/1` (a zoned value shifted to UTC first); `Date` and
`Time` to ISO 8601; a `Decimal` through `DecimalPrecision.bind_form/1`; a map
or list to JSON, raising `UnencodableParameterError` when Jason refuses.
`bind_form/1` decides from the `Decimal` struct and never writes the value
out, so a value of any width or exponent gets an int64 form, a float64 form,
or a `DecimalPrecisionError` — never a `Decimal` exception about the width of
a string nobody needed. Coming back, `XqliteEcto3.loaders/2` prepends one
decoder per Ecto base type; `decimal_decode/1` returns `:error` on a partial
parse, NaN or infinity so Ecto raises its typed load failure, and
`utc_datetime_decode/1` attaches `Etc/UTC` to offset-less text.

`Types.ExactDecimal` sits outside that decimal path on the way in: its
`dump/1` produces a plain string, so `DecimalPrecision.bind_form/1` never sees
the value and no number is ever bound. On the way back the two share one
parse, `DecimalPrecision.parse_finite/1`, with `Decimal`'s 34-significant-digit
and 6144-exponent defaults lifted, so numeric text of any width in a column
reads as the number written under either field type. The way in is narrower
than the way back on purpose: `Types.ExactDecimal.cast/1` and `dump/1` refuse a
value whose written-out form would pass 6178 digit characters, measured by
`DecimalPrecision.written_out_digits/1` without rendering. That check is in the
type, never in the shared parse, so a wider row already in a column keeps
loading.

### 4. Transactions, the state sync, the disconnect guard

`handle_begin/2` with `mode: :transaction` (DBConnection's default marker)
resolves to the connection's `default_transaction_mode` — `:immediate` unless
configured otherwise — and issues `NIF.begin/2`. `mode: :savepoint` inside an
open transaction issues `NIF.savepoint/2`; at top level it returns a
`:savepoint_without_transaction` error and disconnects, because a lone
`SAVEPOINT` would open the transaction deferred and discard the configured
mode. `handle_commit/2` and `handle_rollback/2` split on the same `:savepoint`
marker. Transaction control arriving as ordinary SQL never reaches those
callbacks, so `handle_execute/4` calls `sync_after_transaction_control/2` on
every column-less result and `handle_fetch/4` on every fetch of a cursor with
no result columns; a
statement failing while a transaction is believed open goes through
`disconnect_if_rolled_back/2` — see the state table below.

Two rules sit on that error path. A NIF call inside a checked-out operation
that answers `:connection_closed` — prepare, bind and step on the execute
path, `stream_open`, `stream_get_columns` and `stream_fetch` on the stream
path, and every begin, commit, rollback and savepoint call
(`wrap_transaction_error/1`, `wrap_commit_error/2`), a `BEGIN` or `COMMIT`
still waiting for a lock at the pool's checkout deadline above all —
disconnects, whoever closed the connection, and reports
`%DBConnection.ConnectionError{message: "connection closed during the operation"}`:
that struct is DBConnection's own shape for a dead connection, and
`%XqliteEcto3.Error{type: :connection_closed}` never leaves a checked-out
operation. And the disconnect verdict is taken before any enrichment: a
connection that only rolled its transaction back still reads, so it
disconnects with the reads flow 5 describes already on the error, while one
whose own transaction status could not be read is dropped without them,
keeping the structured details SQLite gave with
`unique_index_lookup: :not_run`.

### 5. Errors, and the two reads on the error path

`Error.wrap/1` produces `%XqliteEcto3.Error{type:, message:, details:}`;
`Driver.wrap_execute_error/6` then runs `UniqueIndexNames.resolve/4` always and
`FkDiagnostics` unless `rich_fk_diagnostics: false`, and stamps
`:statement`. It runs only on a connection the disconnect verdict kept (flow
4). `Ecto.Adapters.SQL`
(`deps/ecto_sql/lib/ecto/adapters/sql.ex:1212`) calls
`Connection.to_constraints/2`, which matches the `Error.Constraint` subtype and
returns `[{:unique, name}]`, `[{:foreign_key, name}, ...]`, `[{:check, name}]`
or `[]` — an empty list makes ecto_sql re-raise the structured error, which is
what NOT NULL and unnamed foreign-key violations do.
`UniqueIndexNames.resolve/4` and `FkDiagnostics` both spend the smaller
of the repo's `:diagnostics_budget_ms` and what the statement's remaining
deadline leaves less a 20 ms reserve, and are skipped for a budget of `0` or
a deadline already inside that reserve. The replay is also skipped when the
statement itself ran longer than that allowance, and it stops before the
second run when the baseline read left less than the first run took
(`FkDiagnostics.second_run_allowance/3`, asked both times).
`FkDiagnostics` additionally
runs every read of its chain under a cancel token fired at that allowance,
its `foreign_key_check` read being a scan of every table; the replayed
statement itself is a write and stays uncancelled, because SQLite rolls
the caller's whole transaction back when it interrupts one. The lookup
counts the message's separators against the parsed
names, reads `pragma_table_list` to find the table's database (more than one
degrades), then runs `PRAGMA index_list` and `PRAGMA index_info` per unique
index, qualified with that `db_name`; on SQLite's index-name message form it
fills `table` and `columns` from `sqlite_schema` and `index_info`.
`FkDiagnostics.wrap_with_replay/7` opens the reserved savepoint
`xqlite_fk_diag`, defers foreign keys, takes a `PRAGMA foreign_key_check`
baseline, replays the failed statement, checks again, and keeps only rows the
baseline did not have — by `{child_table, fk_id}` group counts first, with the
row-level degrade underneath for rowid reuse; `cleanup/1` always rolls back,
releases and resets `defer_foreign_keys`. `wrap_at_commit/4` skips the replay
and so has no baseline: it reports every orphan the check finds.
`Driver.wrap_commit_error/2` calls it at arity 3, so the commit
DBConnection itself issues has no statement deadline and runs on the
configured budget alone; only a `COMMIT` the caller ran as raw SQL
reaches it through `diagnose_fk/6` with a deadline.

### 6. Connect, and URLs

`Connection.child_spec/1` fills in `@default_opts` (`journal_mode: :wal`,
`cache_size: -64_000`, `temp_store: :memory`, `busy_timeout: 5_000`) and
starts `DBConnection.child_spec(XqliteEcto3.Driver, opts)`. It sets no
pool size: Ecto's own default of 10 is already merged into the options
by the time they arrive.
`Driver.connect/1` validates every pragma-bound value first — SQLite's pragma
parser silently picks a default for an unrecognized value, so this layer is the
only one that says no — and has xqlite judge `:limits` on an in-memory
connection (`validate_limits/1`), so a refusal is xqlite's own reason; a value
that connection does not keep as given is refused there too, as
`:invalid_limit_value` with the value SQLite keeps in `in_force`. Then it
opens the database, sets the limits (`put_limits/2`, first, because SQLite reads
the schema under them) and applies pragmas in a fixed
order: `trusted_schema` (SQLite reads the schema under it too), `auto_vacuum`
(before anything writes a page), `busy_timeout`,
`journal_mode`, `foreign_keys`, `cache_size`, `synchronous`, `temp_store`,
`wal_autocheckpoint`, `mmap_size`, and `custom_pragmas` last so explicit
configuration wins. Each PRAGMA write goes through `set_pragma/3`, which waits
for another connection's lock through `Xqlite.retry_busy/3` as the busy
timeout says, the WAL conversion included; read-only connections skip the
write-requiring pragmas; `register_config_hooks/2` installs each `hooks:` entry
on the process name it registers. A failure once the database is open
closes it before the connect answers. Every failure returns `{:error,
Error.wrap(reason)}`, never a raise, so DBConnection can retry.
`XqliteEcto3.__before_compile__/1` injects a default `init/2` into repos
without one, popping `:url` and merging `parse_url!/1`'s output before Ecto's
generic URL handling runs.

### 7. DDL, and what it refuses

`XqliteEcto3.execute_ddl/3` forwards everything except `{:alter, table,
changes}` to `Ecto.Adapters.SQL.execute_ddl/4`, which calls
`Connection.execute_ddl/1` and runs each rendered statement. An alter block
branches three ways: any `:modify` triggers the rebuild; otherwise any
`add_if_not_exists` / `remove_if_exists` is resolved against
`pragma_table_xinfo` by `resolve_conditional_changes/2`, which threads the live
column set through the block so two conditional changes to one column agree;
otherwise the changes pass through.

`Connection.execute_ddl/1` raises `ArgumentError` for what SQLite has no
grammar for, one clause per case:

| Rejected | Because |
| --- | --- |
| a keyword-list `:options` on a table | no SQLite table-option grammar |
| `{:create, %Constraint{}}` with `exclude:`, with `validate: false` or without `check:` | `ADD CONSTRAINT` takes only a CHECK and always checks the stored rows |
| `{:drop_if_exists, %Constraint{}, _}` | `DROP CONSTRAINT` has no `IF EXISTS` form |
| an index with `concurrently: true` | no concurrent index build |
| an index with `only: true` | no inheritance, so nothing to restrict |
| an index with a non-empty `include` | no covering-index clause |
| an index with `using:` set | one index method only |
| an index with `nulls_distinct:` set | NULLs are always distinct |
| a keyword list passed to `execute/1` | no keyword DDL form |

Two more raises sit beside the DDL renderer: `Connection.quote_table/2` rejects
a table prefix (SQLite has no schemas), and `Connection.all/2` rejects a query
carrying `lock:` with `%XqliteEcto3.Error{type: :locks_unsupported}` — the
guard is on the arity every path renders through, so a lock inside a subquery,
a join subquery or a CTE is refused too.

### 8. The table rebuild

`rebuild_table/4` runs only under `support_alter_via_table_rebuild: true`. It
resolves the table's stored spelling from `sqlite_schema`, reads
`pragma_table_list` for the table kind and the `WITHOUT ROWID` / `STRICT`
flags, and runs eleven pre-flight checks, each raising
`RebuildRefusedError` — `reason`, `table`, `construct`, `column`,
`violations`, `details` — with nothing changed: a `references(...)` in the change set; a `collation:` in it; a virtual or shadow
table; a construct no pragma exposes (`rebuild-cannot-preserve` below); a
populated table referencing this one with a row-affecting `ON DELETE` action; a
view or another table's trigger still naming it; the primary key removed; the
key granted to a second column while one is still keyed; a `modify` that would
rewrite stored values into another affinity; a trigger reading a removed
column; and a UNIQUE, foreign key or index left naming a removed column.

It then reads the structure — columns, foreign keys, UNIQUE constraints,
indexes, triggers (main and temp databases), primary-key sort order, the
AUTOINCREMENT declaration and sequence value — takes a
`RebuildVerification.read/2` snapshot, and builds the statements: `PRAGMA
defer_foreign_keys = ON`, `CREATE TABLE <name>__xqlite_new`, the `INSERT INTO
... SELECT` copy (carrying `rowid` explicitly when no INTEGER primary key
aliases it), `DROP TABLE`, `ALTER TABLE ... RENAME TO`, the `sqlite_sequence`
restore, then every index and trigger. `in_wrapping_transaction?/2` asks both
`in_transaction?/1` and `DBConnection.status/2`; if neither reports a
transaction the rebuild checks a connection out and wraps itself in `BEGIN
IMMEDIATE` / `COMMIT`, and the `after` block restores the prior
`defer_foreign_keys` value. Finally `PRAGMA foreign_key_check(<table>)` must
come back empty and `verify_structure!/5` runs `RebuildVerification.verify/3`,
which applies the change set to the pre-rebuild reading (`predict/2`) and
compares it against a fresh reading, raising `RebuildVerificationError` on the
first mismatch — before COMMIT, so the table is unchanged.

### 9. `with_xqlite/3`, `explain_analyze/3`, telemetry

`with_xqlite/3` resolves the repo's dynamic name, reads the pool pid from
`Ecto.Adapter.lookup_meta/1`, and runs `DBConnection.run/3`; inside it,
`DBConnection.execute!/4` with a `%XqliteEcto3.RawConn{}` yields the raw xqlite
connection reference, and `txn_state/2` and `connection_stats/1` are thin
wrappers over that. The same sentinel runs again on the way out of the
callback, raising path included, and the driver answers it from a live
`NIF.transaction_status/1` read: transaction control the callback ran on the
raw handle reached SQLite without passing the statement path that keeps the
cached flag true, and a callback that raises is checked back in without the
status comparison `DBConnection.run/3` makes on the returning path. `explain_analyze/3` compiles the queryable with
`Ecto.Adapters.SQL.to_sql/3`, encodes parameters through the same
`DBConnection.Query.encode/3` production uses, and calls
`Xqlite.explain_analyze/3`; `wrap_in_transaction: true` runs it inside the
`xqlite_explain_analyze` savepoint and always rolls back, letting a rollback
error win over the report. The driver wraps `connect`, the
begin/commit/rollback trio, `handle_execute` and the declare/fetch/deallocate
trio in `:telemetry` spans and emits single events for `disconnect`, `checkout`
and the three statement-cache events; `FkDiagnostics` adds one span,
`classify_dbc/2` adds `result_class` and `error_reason` to stop metadata — the
error, `{:disconnect, error}`, `{:transaction_status, status}`, or
`{:unclassified, answer}` for a callback answer no clause anticipates — and
`Telemetry.OpenTelemetry.attributes/3` maps any event to the stable `db.*` and
`error.type` names, with one name per transaction status.

## State machines

### Transaction status (the driver struct's cached flag)

| State | Event | Next | Moved by |
| --- | --- | --- | --- |
| any | connection opened | from SQLite | `checkout/1` |
| `:idle` | begin, not savepoint | `:transaction` | `handle_begin/2` |
| `:idle` | begin, savepoint | disconnect | `handle_begin/2` |
| `:transaction` | begin, not savepoint | `{:transaction, state}` | `handle_begin/2` |
| `:transaction` | commit, rollback | `:idle` | those callbacks |
| no transaction open | rollback, not savepoint | `{:idle, state}` | `handle_rollback/2` |
| no transaction open | commit or rollback, savepoint | disconnect | `savepoint_to_close/1` |
| any | column-less control SQL | from SQLite | `sync_after_...` |
| any | `with_xqlite/3` callback over | from SQLite | `handle_execute/4` on `RawConn` |
| any | status asked | from SQLite | `handle_status/2` |
| `:transaction` | statement error | disconnect unless still open | the guard |

"From SQLite" means `NIF.transaction_status/1` decides. The guard
(`disconnect_if_rolled_back/2`) keeps the connection only when that read comes
back `true`; both a `false` and a failed read disconnect. The error path reads
it twice, once before the diagnoses and once after: the FK replay runs the
caller's own write again, and a write SQLite answers by rolling back ends the
transaction while the diagnosis is in flight.

Neither status answer moves the flag: the callback ran no statement at
all. DBConnection reads them
as "this cannot run in this transaction status", raises a
`DBConnection.TransactionError` carrying the status and drops the
connection, and `Ecto.Adapters.SQL.Sandbox` turns them into its own
check-out and check-in diagnostics. `handle_rollback/2`'s answer comes
from a live `NIF.transaction_status/1` read, not from the cached flag,
which a `BEGIN` that bypassed `handle_execute/4` leaves stale at
`:idle`. `handle_commit/2` has no such clause: outside the Sandbox it
would turn a raised error into a silent `{:error, :rollback}` on data
that really did commit.

### Managed savepoint depth

| State | Event | Next | Moved by |
| --- | --- | --- | --- |
| `n`, in transaction | begin, savepoint | `n + 1` | `handle_begin/2` |
| `n > 0`, in transaction | commit, savepoint | `n - 1` | `released_savepoint_state/1` |
| `n > 0`, in transaction | rollback, savepoint | `n - 1` | `released_savepoint_state/1` |
| `n`, no transaction | commit or rollback, savepoint | disconnect | `savepoint_to_close/1` |
| `0`, in transaction | commit or rollback, savepoint | disconnect | `savepoint_to_close/1` |
| `n` | full commit or rollback | `0` | commit, rollback callbacks |
| `n` | SQLite reports autocommit | `0` | `refresh_transaction_status/1` |

Both closing callbacks read `NIF.transaction_status/1` before they name a
savepoint, because the counter and the connection can disagree: raw
transaction control in the caller's own SQL ends savepoints the driver
opened. No transaction left is `:savepoint_without_transaction`, a
transaction with the counter at `0` is `:savepoint_counter_underflow`, and
both disconnect. A counter above `0` whose savepoints a raw `RELEASE` or
`ROLLBACK TO` removed cannot be told apart from a healthy one by any
side-effect-free read, so it keeps SQLite's own `:sqlite_failure`.

Under `Ecto.Adapters.SQL.Sandbox` the wrapper transaction opens with `mode:
:transaction` (`deps/ecto_sql/lib/ecto/adapters/sql/sandbox.ex:657`) and a
`Repo.transaction` in the test body arrives as `mode: :savepoint` (line 359).
A `Repo.transaction` nested inside that one opens no savepoint at all —
DBConnection runs a nested body inside the transaction already open — so the
counter is `0` or `1`, not the test's nesting depth.

### Statement cache (per connection)

| State | Event | Next | Moved by |
| --- | --- | --- | --- |
| miss | prepare succeeds | cached, last use set | `insert_stmt/3` |
| miss | prepare refuses (`:multiple_statements`, …) | that reason returned, nothing cached | `prepare_and_cache/2` |
| hit | statement reused | last use renewed | `touch_stmt/2` |
| over capacity | insert | the row used longest ago deleted, its statement finalized | `evict_over_capacity/1` |
| cached | its reset after a run fails | taken out and finalized, the next run prepares it again | `pristine_stmt/2` |
| any | disconnect | all finalized, table deleted | `disconnect/2`, after it signals the connection's cancel token |
| any | the connection's process ends without a disconnect | table gone with its owner | the Erlang VM |
| table gone | a caller that still holds the connection runs a statement | runs uncached, no cache event | `run_statement/4` |

Capacity is `statement_cache_size`, default 50; `0` bypasses the cache
entirely (`run_statement/4`). The cache is one ETS table per connection,
made in `connect/1`, with a row of SQL text, statement and last use per
statement. The driver's state holds only the table's reference, because
DBConnection copies the whole state around every callback.

## Shared facts with consumers

Facts more than one place depends on. The complete consumer list and the
`rg` / `ast-grep` anchors for every row live in the invariant registry, in the
review-records directory `AGENTS.md` points at; this table is the readable
half. Producers are relative to `lib/xqlite_ecto3/`, pins to
`test/xqlite_ecto3/`.

| id | statement | producer | pin |
| --- | --- | --- | --- |
| `datetime-text-form` | Datetimes store as `YYYY-MM-DD HH:MM:SS[.ffffff]`: space separator, no `T`, no `Z`. | `query.ex:sqlite_datetime/1` | `datetime_add_form_test.exs: "datetime_add renders the stored text form: space separator, no designator"` |
| `real-affinity-numeric` | A spelling SQLite would give REAL affinity renders `NUMERIC`, so an integer-exact value past 2^53 is not rounded in. | `data_type.ex:column_type/2`, `sqlite_affinity/1` | `data_type_test.exs: "any unrecognized spelling SQLite would give REAL affinity"` |
| `decimal-numeric-bind` | A `Decimal` of any width or exponent binds as an exact int64 or float64, never as text; one with no exact form raises. | `decimal_precision.ex:bind_form/1` | `decimal_precision_test.exs: "an int64 whole number stores as an exact INTEGER"` |
| `binary-id-storage` | `config :xqlite_ecto3, :binary_id_storage` governs the `:binary_id` dumper/loader chain, the `Ecto.UUID` dumper, the migration column type and the query-parameter `CAST` together, and every one of them reads it through the one public `XqliteEcto3.binary_id_storage/0`, which refuses a value that is neither `:string` nor `:binary`. Under `:binary` every UUID kind binds a `%Xqlite.Blob{}`, so the storage class never depends on the bytes. Sixteen raw bytes going in are a UUID in either mode; coming out they are expanded only under `:binary`. | `xqlite_ecto3.ex:binary_id_storage/0` | `binary_id_storage_test.exs: ":binary_id and :uuid map to BLOB when :binary"`, `"every run-time reader goes through that reader"` |
| `busy-timeout-int32` | `busy_timeout` must be an integer in `0..2_147_483_647`, outside which SQLite clamps to 0 and stops waiting, or `:infinity`, which is not forever: the connection gets 2_147_483_647 ms, about 24.8 days, the most SQLite takes. | `driver.ex:validate_busy_timeout/1` | `driver_connect_pragmas_test.exs: "the int32 boundaries connect and read back exactly"`, `":infinity connects and reads back as the most SQLite takes"` |
| `diagnostics-budget-is-a-repo-option` | The unique-index-name lookup and the FK-diagnostics replay spend at most `:diagnostics_budget_ms` (default 500; `0` turns both off), checked before every read; `busy_timeout` is not consulted for it. The failed statement's remaining deadline caps it: each spends the smaller of the two less a 20 ms reserve and skips inside that reserve. The replay runs the statement again only when its first run fits that, before the baseline read and once more after it. The replay's reads also carry a cancel token fired at the allowance, so a read that outlives it is cancelled, its wait for another connection's lock included, which otherwise ends on `busy_timeout`; the replayed write and the savepoint release after it carry no token and wait on `busy_timeout` alone, as each read of the lookup does. | `driver.ex:validate_diagnostics_budget_ms/1`, `unique_index_names.ex:resolve/4`, `fk_diagnostics.ex` | `diagnostics_budget_law_test.exs` |
| `with-xqlite-fresh-checkout` | `with_xqlite/3` always starts its own checkout, so it must never be nested inside a transaction, a checkout, or itself. | `xqlite_ecto3.ex:with_xqlite/3` | unpinned |
| `transaction-status-source` | `NIF.transaction_status/1` is the only answer to whether a transaction is open; the driver field caches it. Every decision that turns on the answer reads it live: the rollback status answer, the error path before and after its diagnoses, both savepoint-mode closes, and the way out of a `with_xqlite/3` callback. | `driver.ex:refresh_transaction_status/1`, `savepoint_to_close/1` | `driver_transaction_state_test.exs: "stale :idle cache is corrected to :transaction after raw BEGIN"` |
| `transaction-control-keywords` | `BEGIN`, `COMMIT`, `END`, `ROLLBACK`, `SAVEPOINT`, `RELEASE`, found past whitespace, both comment forms, semicolons and a UTF-8 BOM. | `driver.ex:leading_keyword/1` | `driver_transaction_state_test.exs: "a BOM-prefixed BEGIN updates the cached flag"` |
| `savepoint-names` | Managed savepoints are `xqlite_sp_<4-byte hex prefix>_<n>`; three other savepoint names are reserved constants. | `driver.ex:savepoint_name/2` | `driver_transaction_state_test.exs: "raw SAVEPOINT xqlite_sp_0 by user does not collide with managed stack"` |
| `changes-need-total-changes` | A changed-row count is reported only when `sqlite3_total_changes()` moved, because `sqlite3_changes()` is sticky. | `driver.ex:changes_since/2` | `driver_statement_cache_test.exs: "DDL after a DML through the cache reports zero, not the stale change count"` |
| `error-type-atom` | Every adapter error is one `%XqliteEcto3.Error{}` with a typed `:type` atom and a per-class `:details` struct; classification never reads message text. The driver builds four types of its own outside `wrap/1`: `:invalid_transaction_mode`, `:savepoint_without_transaction`, `:savepoint_counter_underflow`, and the connect refusals. | `error.ex:wrap/1`, `driver.ex` | `error_wrap_test.exs: "handles every constraint subtype atom"` |
| `error-path-cap-24` | Both error-path reads stop at 24 items: 24 FK violations materialized, 24 unique indexes examined. | `fk_diagnostics.ex:@violation_cap`, `unique_index_names.ex:@max_candidate_lookups` | `unique_index_names_test.exs: "more named unique indexes than the lookup cap degrade to the derived name"` |
| `unique-index-emission-rule` | A real index name is emitted only for a single non-autoindex candidate; anything else falls back to `"<table>_<cols>_index"`. | `connection.ex:unique_constraints/1` | `unique_index_names_test.exs: "ambiguous candidates are recorded but the derived name is emitted"` |
| `fk-name-convention` | A foreign-key constraint name is `"<table>_<col>[_<col>...]_fkey"`, Ecto's default for `references/3`. | `fk_diagnostics.ex:synthesize_name/2`, `connection.ex:reference_name/3` | `fk_diagnostics_test.exs: "compound FK reports both columns and a joined name"` |
| `fk-diagnostics-status` | `details.fk_diagnostics` is `:not_run`, `:ok`, `{:truncated, total}` or `{:unavailable, reason}`, and never replaces the error. | `fk_diagnostics.ex:enrich/4` | `fk_diagnostics_test.exs: "violations past the cap are truncated with the total on the status"` |
| `telemetry-metadata-contract` | Every event but the `connect` span carries `:conn`; `error_reason` is the error, `{:disconnect, error}`, or `{:transaction_status, status}` for a callback that refused on the transaction status; `:exception` carries neither field. | `driver.ex:classify_dbc/2` | `telemetry_test.exs: "checkout fires single event"` |
| `sql-text-escaping` | An identifier doubles an embedded `"`; a string literal doubles `'` and leaves the backslash alone; a JSON path key escapes both. | `connection.ex:escape_identifier/1`, `escape_string/1`, `escape_json_key/1` | `escape_roundtrip_law_test.exs: "a generated table and column name survive a round trip"` |
| `ascii-case-folding` | Names resolve by ASCII case folding; the rebuild emits the stored spelling and scratches to `"<name>__xqlite_new"`. | `xqlite_ecto3.ex:folded/1`, `transient_name/1` | `table_rebuild_test.exs: "a modify spelled in another case reaches the stored column"` |
| `rebuild-cannot-preserve` | Generated columns, `WITHOUT ROWID`, `STRICT`, `CHECK`, `COLLATE`, `DEFERRABLE` and `ON CONFLICT` each stop the rebuild. | `xqlite_ecto3.ex:unpreservable_kind/4` | `table_rebuild_preservation_test.exs: "a WITHOUT ROWID table refuses the rebuild and stays intact"` |
| `shared-create-text-predicates` | One reading of a stored `CREATE TABLE` text serves the engine and its verifier: the AUTOINCREMENT test plus two text scrubbers. | `rebuild_verification.ex:autoincrement_declared?/1`, `without_string_literals/1`, `without_string_literals_or_names/1` | `rebuild_verification_test.exs: "a literal naming AUTOINCREMENT is not a declaration"` |
| `one-rule-for-defaults` | A migration `default:` renders and is refused the same on the plain ALTER, the rebuild, and the rebuild's prediction. | `data_type.ex:json_default/2`, `unsupported_default!/3` | `rebuild_verification_test.exs: "a struct default is refused, not predicted"` |
| `bare-typename-rule` | `bare_typename?/1` decides whether a declared type renders bare: the migration passthrough refuses, the rebuild quotes. | `data_type.ex:bare_typename?/1` | `data_type_test.exs: "SQLite keywords in type position"` |
| `pragma-defaults-in-two-places` | `journal_mode: :wal`, `cache_size: -64_000`, `temp_store: :memory` and `busy_timeout: 5_000` live in two lists and must agree. | `connection.ex:@default_opts`, `driver.ex:connect/1` | `driver_connect_pragmas_test.exs: "cache_size and foreign_keys keep the adapter defaults when absent"` |
| `url-params-match-connect-validators` | The URL allowlist coerces to exactly what the connect validators accept, so a refusable value is refused at parse time. | `url.ex:@param_specs` | `url_test.exs: "rejects values past int32 max — connect would refuse them"` |
| `exact-decimal-text-canonical` | `Types.ExactDecimal` stores a finite `Decimal` as `Decimal.to_string(:normal, max_digits: :infinity)` in a `TEXT` column (plain digits, the written scale kept, a positive exponent expanded), loads it back with `Decimal.parse`'s digit and exponent limits lifted, never binds a number, returns `:error` for a non-finite value or any other term, and compares with `Decimal.equal?/2`, so SQL ordering, ranges and equality on the column are textual. | `types/exact_decimal.ex:dump/1`, `load/1` | `types/exact_decimal_test.exs: "a 40-digit string is accepted here and refused by Ecto's :decimal"` |
| `disconnect-verdict-before-enrichment` | On a failed statement the driver takes the disconnect verdict (`transaction_verdict/1`: `:keep`, `:rolled_back` or `:unusable`) before any enrichment read; a rolled-back transaction still enriches and disconnects, and only a connection whose status read failed is dropped unenriched with `unique_index_lookup: :not_run`. The verdict is taken once more after enrichment (`disconnect_if_rolled_back/2` runs after `wrap_execute_error/6`), because the foreign-key replay is itself a write: a first `:keep` can still end in a disconnect when the replay ended the transaction. | `driver.ex:execute_error/6`, `transaction_verdict/1` | `driver_transaction_state_test.exs: "a violation that takes the transaction down still names its index"` |
| `json-parameter-refusal` | A map or list parameter Jason cannot encode is refused with `UnencodableParameterError` carrying the value, its index and the reason (a `Jason.EncodeError`, a `Protocol.UndefinedError`, or the `ArgumentError` from `Decimal`'s print limit); the limit is not lifted and no bare exception escapes `encode_json/2`. | `query.ex:encode_json/2` | `query_encoding_test.exs: "a nested decimal follows the same numeric guard as a bare one"` |
| `decimal-text-parse-lifted` | Numeric text loads into a `Decimal` through `DecimalPrecision.parse_finite/1`: `Decimal.parse` with the digit and exponent limits lifted, the whole string consumed, a finite result; anything else is `:error` (Ecto's typed load failure under a `:decimal` field, the type's own `:error` under `Types.ExactDecimal`), never a raise. | `decimal_precision.ex:parse_finite/1` | `types_roundtrip_matrix_test.exs: "numeric text under a :decimal field loads as the number written: 35 nines"` |
| `rebuild-refusal-is-structured` | Every pre-flight refusal on the table rebuild, and the `:add`-with-a-SQL-fragment-default guard that runs whatever the rebuild flag says, raises one `XqliteEcto3.RebuildRefusedError`, never a bare `ArgumentError` or `RuntimeError`; it carries `reason` (which check refused), `table`, `construct`, `column`, `violations` (the `PRAGMA foreign_key_check` rows, only for `:foreign_key_violations`) and `details` (the extra per-reason facts), always before the first destructive statement runs. | `rebuild_refused.ex:RebuildRefusedError` | `table_rebuild_test.exs: "raises clearly when the flag is off"` |
| `cancellable-calls-share-one-canceller` | Every cancellable SQLite call on the driver — a one-shot execute, a cached-statement execute, (since `Repo.stream/2` started honoring `:timeout`) each batch a stream fetches, and the foreign-key replay's bounded reads (`fk_diagnostics.ex:collect_under_token/3`) — creates its own cancel token and hands it to `spawn_canceller/2`; a non-positive `:timeout` cancels at once instead of raising inside the unlinked canceller process, and a fired cancellation surfaces the same way on every path: `%DBConnection.ConnectionError{message: "query timed out"}`. | `cancellation.ex:spawn_canceller/2` | `cancellation_test.exs: "a negative timeout cancels at once instead of running unbounded"` |
| `pooled-private-memory-refused` | A private in-memory database — `":memory:"`, the empty string, or a `file:` URI naming an in-memory database without `cache=shared` — refuses to start when `pool_size` is more than 1, because every pooled connection would open its own separate empty database; the check runs once in `child_spec/1`, before any connection opens, and raises a bare `ArgumentError` naming the database and the pool size. | `connection.ex:refuse_pooled_private_memory/1` | `pooled_memory_database_test.exs: "a named in-memory database is refused for a pool"` |
| `busy-slot-through-pooled-handle` | xqlite (0.17) holds every connection's single busy slot from the open on, so a busy observer or retry policy installed through `with_xqlite/3` stays on that pooled connection for its life but never changes whether a call waits: every `Xqlite` function that runs SQL waits in the calling process as the busy timeout, or an installed policy, says, and every observer hears each wait. `PRAGMA busy_timeout` read through SQL answers 0 on every connection, `Xqlite.get_busy_timeout/1` reads the wait, and `PRAGMA busy_timeout = N` through `Repo.query/3` or on the handle sets it as `Xqlite.put_busy_timeout/2` does. A raw `XqliteNIF` call on the handle answers busy at once; call the `Xqlite` function or wrap the raw call in `Xqlite.retry_busy/3`. A connection left fail-fast (`busy_timeout` 0 or a policy with no retries) fails contended writes for the pool's life. | `xqlite_ecto3.ex:with_xqlite/3` | `busy_slot_law_test.exs: "one observer sees the wait it does not change"` |
| `exclusion-list-matches-tags-doc` | Every exclusion tag and every location tuple has a doc row and the reverse; both whole-file skips have a doc row; every tuple names a `test` line. | `test/test_helper.exs`, `ECTO_INTEGRATION_TAGS.md`, `test/ecto3_integration/all_test.exs` | `exclusion_artifacts_test.exs: "every exclusion tag has a doc row marked excluded, and vice versa"`, `"every location tuple has a doc row, and every pointer names a test line"`, `"both whole-file skips have doc rows"` |

## Build facts

- Telemetry is `config :xqlite_ecto3, :telemetry_enabled`, read with
  `Application.compile_env/3` in `telemetry.ex`; changing it needs `mix
  deps.compile xqlite_ecto3 --force`. The sibling `config :xqlite,
  :telemetry_enabled` gates the xqlite-level events.
- UUID storage is `config :xqlite_ecto3, :binary_id_storage`, read at run time
  through `XqliteEcto3.binary_id_storage/0` by the call sites under
  `binary-id-storage` above, in `xqlite_ecto3.ex`, `data_type.ex` and
  `connection.ex`. `Connection.child_spec/1` reads it once more so a value
  that is neither `:string` nor `:binary` is refused at boot. The `:uuid`
  dumper is one of them: it picks its whole chain from the setting.
- Warnings are errors everywhere: `elixirc_options` in `mix.exs` for `lib/`,
  and the `test: "test --warnings-as-errors"` alias for `.exs` files. The one
  exemption is `test/ecto3_integration/all_test.exs`, which
  `lib/mix/tasks/test_seq.ex:warnings_args/1` runs with
  `--no-warnings-as-errors` because the vendored upstream files carry warnings.
- `mix verify` chains format check, compile, `deps.audit`, `sobelow --skip
  --exit low`, `dialyzer`, the sequential suite and a
  `scripts/tree_fingerprint.exs --stamp` run; sobelow's role-inherent findings
  carry inline `# sobelow_skip` marks.
- The xqlite dependency is pinned at patch level in `mix.exs` because xqlite is
  pre-1.0 and its minor version is where it breaks; `XQLITE_PATH` swaps it for
  a path dependency with `override: true`, which hides breakage against the
  released package. SQLite itself is bundled by xqlite, and no build option
  here affects it.
