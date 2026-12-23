# xqlite_ecto3 vs ecto_sqlite3 benchmarks

Standalone project, deliberately outside the package: its lockfile
pins both adapters explicitly (ecto_sqlite3 from Hex; xqlite_ecto3 +
xqlite from the local working copies).

```bash
cd bench
export XQLITE_BUILD=true MIX_ENV=prod
mix deps.get
mix run bench.exs
```

`XQLITE_BUILD=true` and `config/config.exs` build both NIFs from source.

Knobs: `BENCH_TIME`, `BENCH_WARMUP`, `BENCH_MEMORY_TIME` (seconds).

Methodology: identical schemas and pragmas on both adapters (WAL,
synchronous NORMAL, 64 MB cache, 5 s busy timeout, autocheckpoint
1000), file-backed databases under `bench/tmp/`, `pool_size: 1`,
logging off, stock defaults otherwise (xqlite telemetry compiled out,
FK diagnostics off). The settings read back from both connections, the
library versions and the bundled SQLite versions are printed at startup.

Every timed function checks its own result; the calls and the failures
are printed per scenario and side.

The cancellation section measures, on both sides, the wall time from
issuing a doomed query with a 100 ms `:timeout` until control is back,
and the wall time of the next query on that repo.

Run benchmarks ONLY on a quiet machine. Results are recorded in the
maintainer's internal ledger before any public figures are written.
