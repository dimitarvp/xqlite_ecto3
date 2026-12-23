# Comparative benchmarks: xqlite_ecto3 vs ecto_sqlite3.
#
# Methodology: identical schemas, identical pragmas (see Bench.Setup),
# file-backed DBs under bench/tmp/, pool_size 1, logging off, stock
# adapter defaults otherwise (telemetry compiled out, no FK
# diagnostics). Each adapter gets its own database file. Bundled
# SQLite versions are printed — each library brings its own, so they
# cannot be equalized, only disclosed.
#
# Run:  cd bench && mix deps.get && MIX_ENV=prod mix run bench.exs
# (prod is REQUIRED for honest numbers: dev builds the Rust NIF
# unoptimized while exqlite always compiles its C at -O2)
# Knobs: BENCH_TIME / BENCH_WARMUP / BENCH_MEMORY_TIME (seconds).

import Ecto.Query

alias Bench.{Post, Setup, Sqlite3Repo, User, UserU, UserW, XqliteRepo}

dir = Path.join(__DIR__, "tmp")
:ok = Setup.start_all!(dir)

IO.inspect(Setup.versions(), label: "environment")
IO.inspect(Setup.pragmas_in_effect(XqliteRepo), label: "settings xqlite_ecto3")
IO.inspect(Setup.pragmas_in_effect(Sqlite3Repo), label: "settings ecto_sqlite3")

# ---------------------------------------------------------------------------
# Seed read-path data: 10_000 users, 5 posts each, in BOTH databases.
# ---------------------------------------------------------------------------
for repo <- [XqliteRepo, Sqlite3Repo] do
  :ok = Setup.seed_users!(repo, User, 10_000)
  :ok = Setup.seed_users!(repo, UserU, 10_000)
  :ok = Setup.seed_posts!(repo, 5)
end

time = String.to_integer(System.get_env("BENCH_TIME", "5"))
warmup = String.to_integer(System.get_env("BENCH_WARMUP", "2"))
memory_time = String.to_integer(System.get_env("BENCH_MEMORY_TIME", "1"))

# Every timed function answers whether its result was the right one. A wrong
# answer and a raise both count as a failure; warmup and memory runs count too.
correct? = fn run ->
  try do
    run.()
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end

bench = fn name, scenarios ->
  IO.puts("\n=== #{name} ===")
  counts = Map.new(scenarios, fn {side, _run} -> {side, :counters.new(2, [])} end)

  counted =
    Map.new(scenarios, fn {side, run} ->
      count = Map.fetch!(counts, side)

      {side,
       fn ->
         :counters.add(count, 1, 1)
         if not correct?.(run), do: :counters.add(count, 2, 1)
       end}
    end)

  Benchee.run(counted,
    time: time,
    warmup: warmup,
    memory_time: memory_time,
    print: [configuration: false]
  )

  for {side, count} <- counts do
    IO.puts("#{side}: #{:counters.get(count, 1)} calls, #{:counters.get(count, 2)} failures")
  end
end

uniq = :erlang.unique_integer([:positive])
now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

insert_one = fn repo ->
  i = :erlang.unique_integer([:positive])
  user = repo.insert!(%UserW{name: "n#{i}", email: "i#{uniq}_#{i}@x.local", age: 30})
  is_integer(user.id)
end

bulk_rows = fn n ->
  base = :erlang.unique_integer([:positive])

  for i <- 1..n do
    %{
      name: "bulk #{i}",
      email: "bulk#{base}_#{i}@x.local",
      age: rem(i, 80),
      active: true,
      inserted_at: now,
      updated_at: now
    }
  end
end

# ---------------------------------------------------------------------------
bench.("single insert", %{
  "xqlite_ecto3" => fn -> insert_one.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> insert_one.(Sqlite3Repo) end
})

bench.("bulk insert_all 1000 rows", %{
  "xqlite_ecto3" => fn -> XqliteRepo.insert_all(UserW, bulk_rows.(1000)) == {1000, nil} end,
  "ecto_sqlite3" => fn -> Sqlite3Repo.insert_all(UserW, bulk_rows.(1000)) == {1000, nil} end
})

upsert = fn repo ->
  i = rem(:erlang.unique_integer([:positive]), 10_000) + 1

  user =
    repo.insert!(
      %UserU{name: "upserted", email: "user#{i}@bench.local", age: 1},
      on_conflict: [set: [age: 1, updated_at: now]],
      conflict_target: :email
    )

  # the id of the row that was already there
  user.id == i
end

bench.("upsert on existing email", %{
  "xqlite_ecto3" => fn -> upsert.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> upsert.(Sqlite3Repo) end
})

# ---------------------------------------------------------------------------
point = fn repo ->
  id = rem(:erlang.unique_integer([:positive]), 9000) + 1
  user = repo.get!(User, id)
  user.id == id
end

bench.("point read by primary key", %{
  "xqlite_ecto3" => fn -> point.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> point.(Sqlite3Repo) end
})

range = fn repo ->
  rows =
    repo.all(from(u in User, where: u.age > 40 and u.active == true, order_by: u.age, limit: 100))

  length(rows) == 100
end

bench.("range scan, where + order + limit 100", %{
  "xqlite_ecto3" => fn -> range.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> range.(Sqlite3Repo) end
})

join = fn repo ->
  rows =
    repo.all(
      from(p in Post,
        join: u in assoc(p, :user),
        where: u.age > 60,
        select: {p.title, u.name},
        limit: 200
      )
    )

  length(rows) == 200
end

bench.("join posts->users, limit 200", %{
  "xqlite_ecto3" => fn -> join.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> join.(Sqlite3Repo) end
})

# The seed makes every even user active, with an age of rem(i, 80).
aggregate = fn repo ->
  repo.one(from(u in User, where: u.active == true, select: {count(u.id), avg(u.age)})) ==
    {5000, 39.0}
end

bench.("aggregate count+avg over 10k", %{
  "xqlite_ecto3" => fn -> aggregate.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> aggregate.(Sqlite3Repo) end
})

stream = fn repo ->
  repo.transaction(fn ->
    repo.stream(from(u in User), max_rows: 500)
    |> Stream.map(& &1.id)
    |> Enum.reduce(0, fn _, acc -> acc + 1 end)
  end) == {:ok, 10_000}
end

bench.("stream 10k rows (max_rows 500)", %{
  "xqlite_ecto3" => fn -> stream.(XqliteRepo) end,
  "ecto_sqlite3" => fn -> stream.(Sqlite3Repo) end
})

# ---------------------------------------------------------------------------
# Cancellation: the wall time from issuing a doomed query with a 100 ms
# :timeout until control is back, then the wall time of the next query,
# which answers only once the connection is free of the doomed one.
# ---------------------------------------------------------------------------
IO.puts("\n=== cancellation, timeout 100 ms ===")

slow_sql = """
WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x < 200000000)
SELECT count(*) FROM n
"""

summary = fn microseconds ->
  avg = Enum.sum(microseconds) / length(microseconds)

  [avg, Enum.min(microseconds), Enum.max(microseconds)]
  |> Enum.map_join(" / ", fn us -> :erlang.float_to_binary(us / 1000, decimals: 3) end)
end

for {side, repo} <- [{"xqlite_ecto3", XqliteRepo}, {"ecto_sqlite3", Sqlite3Repo}] do
  runs =
    for _ <- 1..10 do
      t0 = System.monotonic_time(:microsecond)
      finished? = correct?.(fn -> repo.query!(slow_sql, [], timeout: 100).num_rows == 1 end)
      t1 = System.monotonic_time(:microsecond)
      answered? = correct?.(fn -> repo.query!("SELECT 1").rows == [[1]] end)
      t2 = System.monotonic_time(:microsecond)
      {t1 - t0, t2 - t1, not finished? and answered?}
    end

  IO.puts(
    "#{side}: control back after #{summary.(for {us, _, _} <- runs, do: us)} ms, " <>
      "next query #{summary.(for {_, us, _} <- runs, do: us)} ms (avg / min / max), " <>
      "#{length(runs)} calls, #{Enum.count(runs, fn {_, _, ok?} -> not ok? end)} failures"
  )
end
