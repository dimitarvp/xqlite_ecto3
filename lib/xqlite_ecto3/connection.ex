defmodule XqliteEcto3.Connection do
  @moduledoc """
  Implements `Ecto.Adapters.SQL.Connection` for SQLite via xqlite.

  The SQL generation layer (all/1, insert/7, execute_ddl/1, etc.) is adapted
  from ecto_sqlite3 v0.22.0 (MIT, by warmwaffles). The connection plumbing
  and error mapping are xqlite-native.
  """

  @behaviour Ecto.Adapters.SQL.Connection

  import XqliteEcto3.DataType

  alias Ecto.Adapters.SQL
  alias Ecto.Migration.Constraint
  alias Ecto.Migration.Index
  alias Ecto.Migration.Reference
  alias Ecto.Migration.Table
  alias Ecto.Query.BooleanExpr
  alias Ecto.Query.ByExpr
  alias Ecto.Query.JoinExpr
  alias Ecto.Query.QueryExpr
  alias Ecto.Query.WithExpr

  @parent_as __MODULE__

  @default_opts [
    journal_mode: :wal,
    cache_size: -64_000,
    temp_store: :memory,
    busy_timeout: 5_000
  ]

  # Operators handled by the generated handle_call/2 clauses below. Must match
  # the keys of the `binary_ops` keyword list used for code generation.
  @binary_ops [:==, :!=, :<=, :>=, :<, :>, :+, :-, :*, :/, :and, :or, :like]

  @impl true
  def child_spec(opts) do
    :ok = refuse_pooled_private_memory(opts)
    # Reading it once here turns a misspelled :binary_id_storage into a
    # refusal at boot instead of one at the first insert.
    _mode = XqliteEcto3.binary_id_storage()

    opts = merge_defaults(opts)
    DBConnection.child_spec(XqliteEcto3.Driver, opts)
  end

  @impl true
  def prepare_execute(conn, _name, sql, params, opts) do
    query = %XqliteEcto3.Query{statement: sql, ref: make_ref()}
    DBConnection.prepare_execute(conn, query, params, opts)
  end

  @impl true
  def execute(conn, %XqliteEcto3.Query{ref: ref} = cached, params, opts) when ref != nil do
    DBConnection.execute(conn, cached, params, opts)
  end

  def execute(conn, %XqliteEcto3.Query{} = query, params, opts) do
    prepare_execute(conn, "", query.statement, params, opts)
  end

  def execute(conn, sql, params, opts) when is_binary(sql) or is_list(sql) do
    query = %XqliteEcto3.Query{statement: IO.iodata_to_binary(sql)}

    case DBConnection.prepare_execute(conn, query, params, opts) do
      {:ok, %XqliteEcto3.Query{}, result} -> {:ok, result}
      other -> other
    end
  end

  @impl true
  def query(conn, sql, params, opts) do
    query = %XqliteEcto3.Query{statement: IO.iodata_to_binary(sql)}

    case DBConnection.prepare_execute(conn, query, params, opts) do
      {:ok, %XqliteEcto3.Query{}, result} -> {:ok, result}
      {:error, _} = err -> err
    end
  end

  @impl true
  def query_many(_conn, _sql, _params, _opts) do
    {:error,
     %XqliteEcto3.Error{
       message:
         "query_many is not supported by this adapter (SQLite compiles one " <>
           "statement per prepare call; the adapter chose not to loop over " <>
           "the statement tail and collect multiple result sets)",
       type: :query_many_unsupported
     }}
  end

  @impl true
  def stream(conn, sql, params, opts) do
    query = %XqliteEcto3.Query{statement: sql}
    DBConnection.stream(conn, query, params, opts)
  end

  @impl true
  def read_only_transaction(conn, opts, fun) do
    handle = DBConnection.execute!(conn, %XqliteEcto3.RawConn{}, [])
    {:ok, earlier} = XqliteNIF.get_pragma(handle, "query_only")
    {:ok, _} = XqliteNIF.set_pragma(handle, "query_only", true)

    try do
      DBConnection.transaction(conn, fun, Keyword.put(opts, :mode, :deferred))
    after
      XqliteNIF.set_pragma(handle, "query_only", earlier)
    end
  end

  # xqlite's Rust layer parses SQLite's constraint error message text once
  # and ships structured details (table, columns, index_name, constraint_name)
  # alongside the subtype atom. We read those fields directly.
  @impl true
  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{subtype: :constraint_unique} = d
        },
        _opts
      ) do
    unique_constraints(d)
  end

  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{subtype: :constraint_primary_key} = d
        },
        _opts
      ) do
    named_or_empty(:unique, unique_index_name(d))
  end

  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{subtype: :constraint_rowid} = d
        },
        _opts
      ) do
    named_or_empty(:unique, unique_index_name(d))
  end

  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{
            subtype: :constraint_foreign_key,
            fk_violations: [_ | _] = violations
          }
        },
        _opts
      ) do
    violations
    |> Enum.map(fn v -> {:foreign_key, v.constraint_name} end)
    |> Enum.uniq()
  end

  # SQLite's generic FK error names no constraint (rich diagnostics, the
  # clause above, supply real names). Empty makes ecto_sql re-raise the
  # structured error; a nil name would crash Ecto's suffix/prefix/regex
  # constraint matching — the reference adapters also emit [] here.
  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{subtype: :constraint_foreign_key}
        },
        _opts
      ) do
    []
  end

  def to_constraints(
        %XqliteEcto3.Error{
          details: %XqliteEcto3.Error.Constraint{subtype: :constraint_check} = d
        },
        _opts
      ) do
    named_or_empty(:check, d.constraint_name)
  end

  # NOT NULL deliberately maps to nothing: Ecto has no
  # not_null_constraint/3 to declare, so any emission here raises
  # Ecto.ConstraintError advising an impossible call. Falling through
  # lets the structured error (table and column intact) reach the
  # caller — the reference adapters do the same. The Ecto-side answer
  # is validate_required/2.
  def to_constraints(_, _), do: []

  # A real index name read back from the database (see
  # XqliteEcto3.UniqueIndexNames) wins — but only when it is the single
  # candidate. SQLite never says which index fired, so with several
  # candidates (say a partial or differently collated sibling over the
  # same columns) any of them may be innocent, and Ecto raises for
  # every emitted name a changeset did not declare. Ambiguity therefore
  # falls back to the conventional derived name; the candidates stay
  # readable on the error struct.
  #
  # A lone autoindex candidate means a table-level UNIQUE or the
  # primary key fired. SQLite reserves the sqlite_ prefix, so no user
  # index can carry this name — and no changeset declares it, so the
  # conventional derived name applies.
  # An expression index on the table matches no column list, so the
  # lookup could rule nothing out. Emitting one of its candidates would
  # be a guess; the index SQLite itself named, or the derived name,
  # applies instead.
  defp unique_constraints(
         %XqliteEcto3.Error.Constraint{unique_index_lookup: {:ambiguous, _names}} = d
       ) do
    named_or_empty(:unique, unique_index_name(d))
  end

  defp unique_constraints(
         %XqliteEcto3.Error.Constraint{unique_index_names: ["sqlite_autoindex_" <> _]} = d
       ) do
    named_or_empty(:unique, unique_index_name(d))
  end

  defp unique_constraints(%XqliteEcto3.Error.Constraint{unique_index_names: [name]}) do
    [unique: name]
  end

  defp unique_constraints(%XqliteEcto3.Error.Constraint{} = d) do
    named_or_empty(:unique, unique_index_name(d))
  end

  # A nil name must never leave to_constraints/2: it crashes Ecto's
  # suffix/prefix/regex constraint matching and converts nothing under
  # :exact. Empty makes ecto_sql re-raise the structured error instead.
  # A virtual table (FTS5) reporting a bare "constraint failed" is a
  # live producer of detail-less constraint errors.
  defp named_or_empty(kind, name) when is_binary(name), do: [{kind, name}]
  defp named_or_empty(_kind, _), do: []

  defp unique_index_name(%XqliteEcto3.Error.Constraint{index_name: name}) when is_binary(name),
    do: name

  defp unique_index_name(%XqliteEcto3.Error.Constraint{table: table, columns: [_ | _] = columns})
       when is_binary(table) do
    derive_index_name(table, columns)
  end

  defp unique_index_name(_), do: nil

  defp derive_index_name(table, columns) do
    # Ecto's default :name for unique_constraint is "#{table}_#{column}_index".
    # Mirror that shape so user-supplied defaults match.
    Enum.join([table | columns] ++ ["index"], "_")
  end

  defp merge_defaults(opts) do
    Enum.reduce(@default_opts, opts, fn {key, val}, acc ->
      Keyword.put_new(acc, key, val)
    end)
  end

  # A private in-memory database belongs to the one connection that opened
  # it, so a pool of several is a set of separate empty databases. This runs
  # in the caller's process while the repo starts, unlike the connect
  # validators, which run per connection after `Repo.start_link/1` returned.
  # DBConnection opens one connection when no pool size is given.
  defp refuse_pooled_private_memory(opts) do
    database = Keyword.get(opts, :database)
    pool_size = Keyword.get(opts, :pool_size, 1)

    if is_integer(pool_size) and pool_size > 1 and private_memory_database?(database) do
      raise ArgumentError, pooled_private_memory_message(database, pool_size)
    end

    :ok
  end

  defp private_memory_database?(":memory:"), do: true
  defp private_memory_database?(""), do: true

  # Two ways a `file:` URI opens an in-memory database: the path `:memory:`,
  # and `mode=memory`, which names one. Both are private to the connection
  # that opened them unless the URI also asks for the shared cache.
  defp private_memory_database?("file:" <> rest) do
    {path, params} = split_uri(rest)

    (path == ":memory:" or Map.get(params, "mode") == "memory") and
      Map.get(params, "cache") != "shared"
  end

  defp private_memory_database?(_database), do: false

  defp split_uri(rest) do
    case String.split(rest, "?", parts: 2) do
      [path] -> {path, %{}}
      [path, query] -> {path, URI.decode_query(query)}
    end
  end

  defp pooled_private_memory_message(database, pool_size) do
    """
    A private in-memory database cannot be shared by a pool. Every pooled \
    connection opens its own empty database, so a write on one connection \
    is invisible to all the others.

    Got database: #{inspect(database)} with pool_size: #{pool_size}.

    Either set pool_size: 1, or point the repo at the shared-cache URI \
    "file::memory:?cache=shared", which every connection in the pool opens \
    as the same database.
    """
  end

  @impl true
  def all(query), do: all(query, [])

  # The guard sits here rather than on `all/1` so that a lock carried by
  # a subquery, a join subquery or a CTE — all of which render through
  # this arity — is refused instead of silently dropped.
  @doc false
  def all(%Ecto.Query{lock: lock}, _as_prefix) when lock != nil do
    raise %XqliteEcto3.Error{
      message: "the adapter does not render row locks; SQLite has no FOR UPDATE",
      type: :locks_unsupported,
      details: %{lock: lock}
    }
  end

  def all(query, as_prefix) do
    case query.distinct do
      %ByExpr{expr: exprs} when is_list(exprs) and exprs != [] ->
        distinct_on_all(query, as_prefix)

      _ ->
        plain_all(query, as_prefix)
    end
  end

  defp plain_all(query, as_prefix) do
    sources = create_names(query, as_prefix)

    cte = cte(query, sources)
    from = from(query, sources)
    select = select(query, sources)
    join = join(query, sources)
    where = where(query, sources)
    group_by = group_by(query, sources)
    having = having(query, sources)
    window = window(query, sources)
    combinations = combinations(query, as_prefix)
    order_by = order_by(query, sources)
    limit = limit(query, sources)
    offset = offset(query, sources)

    [
      cte,
      select,
      from,
      join,
      where,
      group_by,
      having,
      window,
      combinations,
      order_by,
      limit,
      offset
    ]
  end

  # SQLite has no DISTINCT ON. Emulate PostgreSQL's semantics: rank each
  # distinct-expression group's rows with ROW_NUMBER() inside a subquery and
  # keep rank 1. Hidden aliased columns (__xq_d*/__xq_o*) carry the distinct
  # and order-by expressions across the subquery boundary; the outer query
  # re-projects only the real select columns (__xq_c*), so the row shape the
  # loader sees is unchanged. Outer ordering is distinct expressions first,
  # then order_by — PostgreSQL's effective DISTINCT ON ordering. Numbered ?N
  # placeholders make parameter binding immune to the clause reordering.
  defp distinct_on_all(%{distinct: %ByExpr{expr: distinct_exprs}} = query, as_prefix) do
    if query.combinations != [] do
      raise Ecto.QueryError,
        query: query,
        message:
          "xqlite_ecto3's DISTINCT ON rewrite cannot be combined with " <>
            "union/intersect/except in the same query"
    end

    sources = create_names(query, as_prefix)
    outer = as_prefix ++ ~c"xq0"
    inner_query = %{query | distinct: nil}
    order_exprs = order_by_exprs(inner_query)

    inner = [
      cte(inner_query, sources),
      distinct_on_inner_select(inner_query, distinct_exprs, order_exprs, sources),
      from(inner_query, sources),
      join(inner_query, sources),
      where(inner_query, sources),
      group_by(inner_query, sources),
      having(inner_query, sources),
      window(inner_query, sources)
    ]

    [
      "SELECT ",
      distinct_on_outer_fields(inner_query, outer),
      " FROM (",
      inner,
      ") AS ",
      outer,
      " WHERE ",
      outer,
      ?.,
      xq_alias("rn"),
      " = 1",
      distinct_on_outer_order(distinct_exprs, order_exprs, outer, query),
      limit(inner_query, sources),
      offset(inner_query, sources)
    ]
  end

  defp order_by_exprs(%{order_bys: order_bys}) do
    Enum.flat_map(order_bys, fn %{expr: expr} -> expr end)
  end

  defp distinct_on_inner_select(query, distinct_exprs, order_exprs, sources) do
    %{select: %{fields: fields}} = query

    [
      "SELECT ",
      distinct_on_inner_fields(fields, sources, query),
      distinct_on_hidden(distinct_exprs, "d", sources, query),
      distinct_on_hidden(order_exprs, "o", sources, query),
      ", ROW_NUMBER() OVER (PARTITION BY ",
      Enum.map_intersperse(distinct_exprs, ", ", fn {_dir, dexpr} ->
        top_level_expr(dexpr, sources, query)
      end),
      distinct_on_window_order(order_exprs, sources, query),
      ") AS ",
      xq_alias("rn")
    ]
  end

  defp distinct_on_inner_fields([], _sources, _query), do: ["1 AS ", xq_alias("c", 0)]

  defp distinct_on_inner_fields(fields, sources, query) do
    fields
    |> Enum.with_index()
    |> Enum.map_intersperse(", ", fn
      {{:&, _, [_]}, _i} ->
        raise Ecto.QueryError,
          query: query,
          message:
            "xqlite_ecto3's DISTINCT ON rewrite cannot alias a whole-source " <>
              "schemaless select; select explicit fields"

      {{key, value}, i} when is_atom(key) ->
        [expr(value, sources, query), " AS ", xq_alias("c", i)]

      {value, i} ->
        [expr(value, sources, query), " AS ", xq_alias("c", i)]
    end)
  end

  defp distinct_on_hidden([], _prefix, _sources, _query), do: []

  defp distinct_on_hidden(exprs, prefix, sources, query) do
    hidden =
      exprs
      |> Enum.with_index()
      |> Enum.map_intersperse(", ", fn {{_dir, hexpr}, i} ->
        [top_level_expr(hexpr, sources, query), " AS ", xq_alias(prefix, i)]
      end)

    [", ", hidden]
  end

  defp distinct_on_window_order([], _sources, _query), do: []

  defp distinct_on_window_order(order_exprs, sources, query) do
    [
      " ORDER BY "
      | Enum.map_intersperse(order_exprs, ", ", &order_by_expr(&1, sources, query))
    ]
  end

  defp distinct_on_outer_fields(%{select: %{fields: []}}, outer) do
    [outer, ?., xq_alias("c", 0)]
  end

  defp distinct_on_outer_fields(%{select: %{fields: fields}}, outer) do
    fields
    |> Enum.with_index()
    |> Enum.map_intersperse(", ", fn
      {{key, _value}, i} when is_atom(key) ->
        [outer, ?., xq_alias("c", i), " AS ", quote_name(key)]

      {_value, i} ->
        [outer, ?., xq_alias("c", i)]
    end)
  end

  defp distinct_on_outer_order(distinct_exprs, order_exprs, outer, query) do
    entries =
      Enum.with_index(distinct_exprs, fn {dir, _}, i -> {dir, "d", i} end) ++
        Enum.with_index(order_exprs, fn {dir, _}, i -> {dir, "o", i} end)

    [
      " ORDER BY "
      | Enum.map_intersperse(entries, ", ", fn {dir, prefix, i} ->
          [outer, ?., xq_alias(prefix, i) | order_dir_suffix(dir, query)]
        end)
    ]
  end

  defp xq_alias(prefix), do: [?", "__xq_", prefix, ?"]
  defp xq_alias(prefix, i), do: [?", "__xq_", prefix, Integer.to_string(i), ?"]

  @impl true
  def update_all(query, prefix \\ nil) do
    %{from: %{source: source}} = query

    sources = create_names(query, [])
    cte = cte(query, sources)
    {from, name} = get_source(query, sources, 0, source)

    fields =
      if prefix do
        update_fields(:on_conflict, query, sources)
      else
        update_fields(:update, query, sources)
      end

    {join, join_wheres} = using_join(query, :update_all, "FROM", sources)
    prefix = prefix || ["UPDATE ", from, " AS ", name, " SET "]
    where = update_where(query, join_wheres, sources)

    [
      cte,
      prefix,
      fields,
      join,
      where,
      returning(query, sources)
    ]
  end

  @impl true
  def delete_all(%Ecto.Query{joins: [_ | _]} = query) do
    delete_all_with_joins(query)
  end

  def delete_all(query) do
    sources = create_names(query, [])
    cte = cte(query, sources)

    from = from(query, sources)
    where = where(query, sources)

    [
      cte,
      "DELETE",
      from,
      where,
      returning(query, sources)
    ]
  end

  # SQLite's DELETE grammar has no JOIN / USING / FROM clauses. We rewrite
  # `DELETE FROM t ...joins... WHERE ...` as
  # `DELETE FROM t WHERE pk IN (SELECT t0.pk FROM t AS t0 ...joins... WHERE ...)`.
  #
  # Conservative by design — any shape we can't confidently rewrite errors out.
  # In particular we need a concrete main source (table + schema) so we can
  # read the primary key. Subquery / fragment / values main-sources are
  # rejected rather than guessed at.
  defp delete_all_with_joins(query) do
    sources = create_names(query, [])
    {main_table_quoted, main_alias, main_schema} = elem(sources, 0)

    assert_concrete_main_source!(main_table_quoted, main_schema, query)
    pk_name = assert_single_pk!(main_schema, query)

    pk_quoted = quote_name(pk_name)
    cte = cte(query, sources)
    from = from(query, sources)
    joins = join(query, sources)
    where = where(query, sources)
    returning = returning(query, sources)

    [
      cte,
      "DELETE FROM ",
      main_table_quoted,
      " WHERE ",
      pk_quoted,
      " IN (SELECT ",
      main_alias,
      ?.,
      pk_quoted,
      from,
      joins,
      where,
      ?),
      returning
    ]
  end

  defp assert_concrete_main_source!(nil, _schema, query) do
    raise Ecto.QueryError,
      query: query,
      message:
        "SQLite does not support DELETE with JOIN. xqlite_ecto3 rewrites it to " <>
          "`DELETE FROM t WHERE pk IN (SELECT ...)`, but the main source is not a " <>
          "concrete table — subqueries, fragments, and values lists can't be rewritten."
  end

  defp assert_concrete_main_source!(_table, nil, query) do
    raise Ecto.QueryError,
      query: query,
      message:
        "SQLite does not support DELETE with JOIN. xqlite_ecto3's rewrite needs a " <>
          "schema-backed main source so it can identify the primary-key column; got " <>
          "a schemaless table (no Ecto schema associated)."
  end

  defp assert_concrete_main_source!(_table, _schema, _query), do: :ok

  defp assert_single_pk!(schema, query) do
    case schema.__schema__(:primary_key) do
      [pk] ->
        schema.__schema__(:field_source, pk)

      [] ->
        raise Ecto.QueryError,
          query: query,
          message:
            "SQLite does not support DELETE with JOIN. xqlite_ecto3's rewrite needs " <>
              "a primary key on #{inspect(schema)} to key the subquery; none is declared."

      pks ->
        raise Ecto.QueryError,
          query: query,
          message:
            "SQLite does not support DELETE with JOIN. xqlite_ecto3's rewrite needs " <>
              "a single-column primary key; #{inspect(schema)} declares composite keys " <>
              "#{inspect(pks)}."
    end
  end

  # ecto_sql 3.14 calls insert/8 (trailing opts) for insert_all but still
  # insert/7 for single-row Repo.insert — the default arg serves both.
  @impl true
  def insert(prefix, table, header, rows, on_conflict, returning, placeholders, opts \\ [])

  def insert(prefix, table, [], [[]], on_conflict, returning, [], _opts) do
    [
      "INSERT INTO ",
      quote_table(prefix, table),
      insert_as(on_conflict),
      " DEFAULT VALUES",
      returning(returning)
    ]
  end

  def insert(prefix, table, header, rows, on_conflict, returning, placeholders, _opts) do
    counter_offset = length(placeholders) + 1

    values =
      if header == [] do
        [" VALUES " | Enum.map_intersperse(rows, ?,, fn _ -> "(DEFAULT)" end)]
      else
        [" (", quote_names(header), ") " | rows_sql(rows, counter_offset, on_conflict)]
      end

    [
      "INSERT INTO ",
      quote_table(prefix, table),
      insert_as(on_conflict),
      values,
      on_conflict(on_conflict, header),
      returning(returning)
    ]
  end

  # SQLite's parser gets confused by INSERT ... SELECT ... FROM t ON CONFLICT:
  # without a terminating WHERE / ORDER BY / LIMIT on the SELECT, the
  # "ON" after FROM reads as the start of a JOIN ON clause, and the
  # parser fails at the subsequent "DO".
  defp rows_sql(%Ecto.Query{} = query, _counter, on_conflict) do
    if upsert?(on_conflict) and needs_upsert_disambiguator?(query) do
      ["SELECT * FROM (", all(query), ") WHERE 1"]
    else
      [all(query)]
    end
  end

  defp rows_sql(rows, counter, _on_conflict), do: insert_all(rows, counter)

  defp upsert?({:raise, _, _}), do: false
  defp upsert?(_), do: true

  defp needs_upsert_disambiguator?(%Ecto.Query{wheres: w, order_bys: o, limit: l} = query) do
    (Enum.empty?(w) or query.combinations != []) and Enum.empty?(o) and is_nil(l)
  end

  @impl true
  def update(prefix, table, fields, filters, returning) do
    fields = Enum.map_intersperse(fields, ", ", &[quote_name(&1), " = ?"])

    filters =
      Enum.map_intersperse(filters, " AND ", fn
        {field, nil} ->
          [quote_name(field), " IS NULL"]

        {field, _value} ->
          [quote_name(field), " = ?"]
      end)

    [
      "UPDATE ",
      quote_table(prefix, table),
      " SET ",
      fields,
      " WHERE ",
      filters,
      returning(returning)
    ]
  end

  @impl true
  def delete(prefix, table, filters, returning) do
    filters =
      Enum.map_intersperse(filters, " AND ", fn
        {field, nil} ->
          [quote_name(field), " IS NULL"]

        {field, _value} ->
          [quote_name(field), " = ?"]
      end)

    [
      "DELETE FROM ",
      quote_table(prefix, table),
      " WHERE ",
      filters,
      returning(returning)
    ]
  end

  @impl true
  # Prefixes EXPLAIN onto Ecto-compiled SQL — adapter-internal input,
  # exactly what every SQL adapter's explain does.
  # sobelow_skip ["SQL.Query"]
  def explain_query(conn, query, params, opts) do
    type = Keyword.get(opts, :type, :query_plan)

    case query(conn, build_explain_query(query, type), params, opts) do
      {:ok, %{rows: _} = result} ->
        case type do
          :query_plan -> {:ok, format_query_plan_explain(result)}
          :instructions -> {:ok, SQL.format_table(result)}
        end

      error ->
        error
    end
  end

  @doc false
  def build_explain_query(query, :query_plan) do
    IO.iodata_to_binary(["EXPLAIN QUERY PLAN ", query])
  end

  def build_explain_query(query, :instructions) do
    IO.iodata_to_binary(["EXPLAIN ", query])
  end

  def build_explain_query(_query, other) do
    raise ArgumentError,
          "unsupported EXPLAIN type #{inspect(other)} — supported: :query_plan (default), " <>
            ":instructions. For runtime row counts and timings see XqliteEcto3.explain_analyze/3."
  end

  # Mimics the ASCII format of the sqlite CLI
  defp format_query_plan_explain(%{rows: rows}) do
    {lines, _} =
      rows
      |> Enum.chunk_every(2, 1, [nil])
      |> Enum.map_reduce(0, fn [[id, parent, _, text], next], depth ->
        {branch, next_depth} =
          case {id, parent, next} do
            {id, _, [_, id, _, _]} -> {"|--", depth + 1}
            {_, p, [_, p, _, _]} -> {"|--", depth}
            _ -> {"`--", depth - 1}
          end

        formatted_line = String.duplicate("|  ", depth) <> branch <> text
        {formatted_line, next_depth}
      end)

    Enum.join(["QUERY PLAN" | lines], "\n")
  end

  @impl true
  def execute_ddl({_command, %Table{options: options}, _}) when is_list(options) do
    raise ArgumentError, "SQLite adapter does not support keyword lists in :options"
  end

  def execute_ddl({:create, %Table{} = table, columns}) do
    {table, composite_pk_def} = composite_pk_definition(table, columns)
    composite_fk_defs = composite_fk_definitions(table, columns)

    [
      [
        "CREATE ",
        modifiers_expr(table),
        "TABLE ",
        quote_table(table.prefix, table.name),
        ?\s,
        ?(,
        column_definitions(table, columns),
        composite_pk_def,
        composite_fk_defs,
        ?),
        options_expr(table.options)
      ]
    ]
  end

  def execute_ddl({:create_if_not_exists, %Table{} = table, columns}) do
    {table, composite_pk_def} = composite_pk_definition(table, columns)
    composite_fk_defs = composite_fk_definitions(table, columns)

    [
      [
        "CREATE ",
        modifiers_expr(table),
        "TABLE IF NOT EXISTS ",
        quote_table(table.prefix, table.name),
        ?\s,
        ?(,
        column_definitions(table, columns),
        composite_pk_def,
        composite_fk_defs,
        ?),
        options_expr(table.options)
      ]
    ]
  end

  def execute_ddl({:drop, %Table{} = table}) do
    [
      [
        "DROP TABLE ",
        quote_table(table.prefix, table.name)
      ]
    ]
  end

  def execute_ddl({:drop, %Table{} = table, _mode}) do
    execute_ddl({:drop, table})
  end

  def execute_ddl({:drop_if_exists, %Table{} = table}) do
    [
      [
        "DROP TABLE IF EXISTS ",
        quote_table(table.prefix, table.name)
      ]
    ]
  end

  def execute_ddl({:drop_if_exists, %Table{} = table, _mode}) do
    execute_ddl({:drop_if_exists, table})
  end

  def execute_ddl({:alter, %Table{} = table, changes}) do
    Enum.map(changes, fn change ->
      [
        "ALTER TABLE ",
        quote_table(table.prefix, table.name),
        ?\s,
        column_change(table, change)
      ]
    end)
  end

  @impl true
  def execute_ddl({_, %Index{concurrently: true}}) do
    raise ArgumentError, "`concurrently` is not supported with SQLite"
  end

  @impl true
  def execute_ddl({_, %Index{only: true}}) do
    raise ArgumentError, "`only` is not supported with SQLite"
  end

  @impl true
  def execute_ddl({_, %Index{include: x}}) when is_list(x) and x != [] do
    raise ArgumentError, "`include` is not supported with SQLite"
  end

  @impl true
  def execute_ddl({_, %Index{using: x}}) when not is_nil(x) do
    raise ArgumentError, "`using` is not supported with SQLite"
  end

  @impl true
  def execute_ddl({_, %Index{nulls_distinct: x}}) when not is_nil(x) do
    raise ArgumentError, "`nulls_distinct` is not supported with SQLite"
  end

  @impl true
  def execute_ddl({:create, %Index{} = index}) do
    fields = Enum.map_intersperse(index.columns, ", ", &index_expr/1)

    [
      [
        "CREATE ",
        if_do(index.unique, "UNIQUE "),
        "INDEX ",
        quote_name(index.name),
        " ON ",
        quote_table(index.prefix, index.table),
        " (",
        fields,
        ?),
        if_do(index.where, [" WHERE ", to_string(index.where)])
      ]
    ]
  end

  @impl true
  def execute_ddl({:create_if_not_exists, %Index{} = index}) do
    fields = Enum.map_intersperse(index.columns, ", ", &index_expr/1)

    [
      [
        "CREATE ",
        if_do(index.unique, "UNIQUE "),
        "INDEX IF NOT EXISTS ",
        quote_name(index.name),
        " ON ",
        quote_table(index.prefix, index.table),
        " (",
        fields,
        ?),
        if_do(index.where, [" WHERE ", to_string(index.where)])
      ]
    ]
  end

  @impl true
  def execute_ddl({:drop, %Index{} = index}) do
    [
      [
        "DROP INDEX ",
        quote_table(index.prefix, index.name)
      ]
    ]
  end

  @impl true
  def execute_ddl({:drop, %Index{} = index, _mode}) do
    execute_ddl({:drop, index})
  end

  @impl true
  def execute_ddl({:drop_if_exists, %Index{} = index}) do
    [
      [
        "DROP INDEX IF EXISTS ",
        quote_table(index.prefix, index.name)
      ]
    ]
  end

  @impl true
  def execute_ddl({:drop_if_exists, %Index{} = index, _mode}) do
    execute_ddl({:drop_if_exists, index})
  end

  @impl true
  def execute_ddl({:rename, %Table{} = current_table, %Table{} = new_table}) do
    [
      [
        "ALTER TABLE ",
        quote_table(current_table.prefix, current_table.name),
        " RENAME TO ",
        quote_table(nil, new_table.name)
      ]
    ]
  end

  @impl true
  def execute_ddl({:rename, %Table{} = current_table, old_col, new_col}) do
    [
      [
        "ALTER TABLE ",
        quote_table(current_table.prefix, current_table.name),
        " RENAME COLUMN ",
        quote_name(old_col),
        " TO ",
        quote_name(new_col)
      ]
    ]
  end

  def execute_ddl({:create, %Constraint{check: check, exclude: nil, validate: true} = constraint})
      when is_binary(check) do
    [
      [
        "ALTER TABLE ",
        quote_table(constraint.prefix, constraint.table),
        " ADD CONSTRAINT ",
        quote_name(constraint.name),
        " CHECK (",
        check,
        ?)
      ]
    ]
  end

  # Ecto.Migration.constraint/3 builds these with `exclude:`, with
  # `validate: false`, or with neither `check:` nor `exclude:`.
  def execute_ddl({:create, %Constraint{}}) do
    raise ArgumentError,
          "SQLite adds only CHECK constraints to a table and always checks the rows it " <>
            "holds: pass :check, without :exclude and without validate: false"
  end

  def execute_ddl({:drop, %Constraint{} = constraint, _mode}) do
    [
      [
        "ALTER TABLE ",
        quote_table(constraint.prefix, constraint.table),
        " DROP CONSTRAINT ",
        quote_name(constraint.name)
      ]
    ]
  end

  def execute_ddl({:drop_if_exists, %Constraint{}, _mode}) do
    raise ArgumentError, "SQLite's DROP CONSTRAINT has no IF EXISTS form"
  end

  def execute_ddl({:rename, %Index{} = index, new_index}) do
    [
      execute_ddl({:drop, index}),
      execute_ddl({:create, %{index | name: new_index}})
    ]
  end

  @impl true
  def execute_ddl(string) when is_binary(string), do: [string]

  @impl true
  def execute_ddl(keyword) when is_list(keyword) do
    raise ArgumentError, "SQLite adapter does not support keyword lists in execute"
  end

  @impl true
  def ddl_logs(_), do: []

  @impl true
  def table_exists_query(table) do
    {"SELECT name FROM sqlite_master WHERE type='table' AND name=? LIMIT 1", [table]}
  end

  defp on_conflict({:raise, _, []}, _header), do: []

  defp on_conflict({:nothing, _, targets}, _header) do
    [" ON CONFLICT ", conflict_target(targets), "DO NOTHING"]
  end

  defp on_conflict({:replace_all, _, {:constraint, _}}, _header) do
    raise ArgumentError, "Upsert in SQLite does not support ON CONSTRAINT"
  end

  defp on_conflict({:replace_all, _, []}, _header) do
    raise ArgumentError, "Upsert in SQLite requires :conflict_target"
  end

  defp on_conflict({:replace_all, _, targets}, header) do
    [" ON CONFLICT ", conflict_target(targets), "DO " | replace(header)]
  end

  defp on_conflict({fields, _, targets}, _header) when is_list(fields) do
    [" ON CONFLICT ", conflict_target(targets), "DO " | replace(fields)]
  end

  defp on_conflict({query, _, targets}, _header) do
    [
      " ON CONFLICT ",
      conflict_target(targets),
      "DO " | update_all(query, "UPDATE SET ")
    ]
  end

  defp conflict_target([]), do: ""

  defp conflict_target({:unsafe_fragment, fragment}), do: [fragment, ?\s]

  defp conflict_target(targets) do
    [?(, Enum.map_intersperse(targets, ?,, &quote_name/1), ?), ?\s]
  end

  defp replace(fields) do
    [
      "UPDATE SET "
      | Enum.map_intersperse(fields, ?,, fn field ->
          quoted = quote_name(field)
          [quoted, " = ", "EXCLUDED." | quoted]
        end)
    ]
  end

  defp insert_all(rows, counter) do
    [
      "VALUES ",
      intersperse_reduce(
        rows,
        ?,,
        counter,
        fn row, counter ->
          {row, counter} = insert_each(row, counter)
          {[?(, row, ?)], counter}
        end
      )
      |> elem(0)
    ]
  end

  defp insert_each(values, counter) do
    intersperse_reduce(values, ?,, counter, fn
      nil, counter ->
        # Ecto pads unevenly-keyed rows in insert_all with nil to signal
        # "this row does not supply this column". SQLite's INSERT expr
        # grammar doesn't accept the DEFAULT keyword inside a VALUES list,
        # so NULL goes in instead — a NOT NULL column without a default
        # then raises a constraint error, and a schema-level default was
        # already filled in by Ecto before the adapter ran.
        {"NULL", counter}

      {%Ecto.Query{} = query, params_counter}, counter ->
        {[?(, all(query), ?)], counter + params_counter}

      {:placeholder, placeholder_index}, counter ->
        {[?? | placeholder_index], counter}

      _, counter ->
        {[??, Integer.to_string(counter)], counter + 1}
    end)
  end

  defp insert_as({%{sources: sources}, _, _}) do
    {_expr, name, _schema} = create_name(sources, 0, [])
    [" AS " | name]
  end

  defp insert_as({_, _, _}) do
    []
  end

  binary_ops = [
    ==: " = ",
    !=: " != ",
    <=: " <= ",
    >=: " >= ",
    <: " < ",
    >: " > ",
    +: " + ",
    -: " - ",
    *: " * ",
    /: " / ",
    and: " AND ",
    or: " OR ",
    like: " LIKE "
  ]

  true = @binary_ops == Keyword.keys(binary_ops)

  Enum.map(binary_ops, fn {op, str} ->
    defp handle_call(unquote(op), 2), do: {:binary_op, unquote(str)}
  end)

  defp handle_call(fun, _arity), do: {:fun, Atom.to_string(fun)}

  defp distinct(nil, _sources, _query), do: []
  defp distinct(%ByExpr{expr: true}, _sources, _query), do: "DISTINCT "
  defp distinct(%ByExpr{expr: false}, _sources, _query), do: []

  defp select(%{select: %{fields: fields}, distinct: distinct} = query, sources) do
    [
      "SELECT ",
      distinct(distinct, sources, query) | select_fields(fields, sources, query)
    ]
  end

  defp select_fields([], _sources, _query), do: "1"

  defp select_fields(fields, sources, query) do
    Enum.map_intersperse(fields, ", ", fn
      {:&, _, [idx]} ->
        case elem(sources, idx) do
          {source, _, nil} ->
            raise Ecto.QueryError,
              query: query,
              message: """
              SQLite does not support selecting all fields from #{source} \
              without a schema. Please specify a schema or specify exactly \
              which fields you want to select\
              """

          {_, source, _} ->
            source
        end

      {key, value} ->
        [expr(value, sources, query), " AS ", quote_name(key)]

      value ->
        expr(value, sources, query)
    end)
  end

  defp from(%{from: %{source: source, hints: hints}} = query, sources) do
    {from, name} = get_source(query, sources, 0, source)

    [
      " FROM ",
      from,
      " AS ",
      name
      | Enum.map(hints, &[?\s | &1])
    ]
  end

  defp cte(
         %{with_ctes: %WithExpr{recursive: recursive, queries: [_ | _] = queries}} = query,
         sources
       ) do
    recursive_opt = if recursive, do: "RECURSIVE ", else: ""
    ctes = Enum.map_intersperse(queries, ", ", &cte_expr(&1, sources, query))

    [
      "WITH ",
      recursive_opt,
      ctes,
      " "
    ]
  end

  defp cte(%{with_ctes: _}, _), do: []

  defp cte_expr({_name, %{operation: operation}, _cte}, _sources, query) when operation != :all do
    raise Ecto.QueryError,
      query: query,
      message: "SQLite does not support data-modifying CTEs (operation: #{inspect(operation)})"
  end

  defp cte_expr({name, _opts, cte}, sources, query) do
    cte_expr({name, cte}, sources, query)
  end

  defp cte_expr({name, cte}, sources, query) do
    if match?(%Ecto.Query{}, cte) and read_in_subquery?(cte, name, false) do
      raise Ecto.QueryError,
        query: cte,
        message:
          "SQLite cannot read the CTE #{inspect(name)} from an operand of its own combination " <>
            "that carries a limit, offset, order_by, distinct on columns, a CTE of its own " <>
            "or a combination with another operator"
    end

    [
      quote_name(name),
      " AS ",
      cte_query(cte, sources, query)
    ]
  end

  defp read_in_subquery?(%{sources: sources, combinations: combinations}, name, in_subquery?) do
    (in_subquery? and Enum.any?(Tuple.to_list(sources), &match?({^name, _, nil}, &1))) or
      Enum.any?(combinations, fn {_operator, operand} = combination ->
        read_in_subquery?(operand, name, in_subquery? or not plain_operand?(combination))
      end)
  end

  defp cte_query(%Ecto.Query{} = query, sources, parent_query) do
    query = put_in(query.aliases[@parent_as], {parent_query, sources})
    ["(", all(query, subquery_as_prefix(sources)), ")"]
  end

  defp cte_query(%QueryExpr{expr: expr}, sources, query) do
    expr(expr, sources, query)
  end

  defp update_fields(type, %{updates: updates} = query, sources) do
    fields =
      for(
        %{expr: expression} <- updates,
        {op, kw} <- expression,
        {key, value} <- kw,
        do: update_op(op, update_key(type, key, query, sources), value, sources, query)
      )

    Enum.intersperse(fields, ", ")
  end

  defp update_key(_kind, key, _query, _sources) do
    quote_name(key)
  end

  defp update_op(:set, quoted_key, value, sources, query) do
    [
      quoted_key,
      " = " | expr(value, sources, query)
    ]
  end

  defp update_op(:inc, quoted_key, value, sources, query) do
    {_, name, _} = elem(sources, 0)

    [
      quoted_key,
      " = ",
      name,
      ?.,
      quoted_key,
      " + " | maybe_paren(value, sources, query)
    ]
  end

  defp update_op(:push, _quoted_key, _value, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message:
        "the push: array operator is not supported by the SQLite adapter" <>
          " (arrays themselves are — stored as JSON text)"
  end

  defp update_op(:pull, _quoted_key, _value, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message:
        "the pull: array operator is not supported by the SQLite adapter" <>
          " (arrays themselves are — stored as JSON text)"
  end

  defp update_op(command, _quoted_key, _value, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "Unknown update operation #{inspect(command)} for SQLite"
  end

  defp using_join(%{joins: []}, _kind, _prefix, _sources), do: {[], []}

  defp using_join(%{joins: joins} = query, kind, prefix, sources) do
    froms =
      Enum.map_intersperse(joins, ", ", fn
        %JoinExpr{qual: qual, ix: ix, source: source} = join when qual in [:inner, :cross] ->
          assert_valid_join(join, query)
          {join, name} = get_source(query, sources, ix, source)
          [join, " AS " | name]

        # Ecto's left, right, full and lateral joins.
        %JoinExpr{qual: qual} ->
          raise Ecto.QueryError,
            query: query,
            message: "#{kind} supports only inner and cross joins, got: `#{inspect(qual)}`"
      end)

    wheres =
      joins
      |> Enum.map(&join_condition(&1, query))
      |> Enum.reject(&(&1.expr == true))

    {[?\s, prefix, ?\s | froms], wheres}
  end

  defp join(%{joins: []}, _sources), do: []

  defp join(%{joins: joins} = query, sources) do
    Enum.map(joins, fn
      %JoinExpr{qual: qual, ix: ix, source: source} = join ->
        assert_valid_join(join, query)

        %BooleanExpr{expr: expression} = join_condition(join, query)
        {join, name} = get_source(query, sources, ix, source)

        [
          join_qual(qual, query),
          join,
          " AS ",
          name,
          join_on(qual, expression, sources, query)
        ]
    end)
  end

  defp assert_valid_join(%JoinExpr{hints: hints}, query) when hints != [] do
    raise Ecto.QueryError,
      query: query,
      message: "join hints are not supported by SQLite"
  end

  defp assert_valid_join(_join_expr, _query), do: :ok

  defp join_condition(%JoinExpr{on: %BooleanExpr{} = condition}, _query), do: condition

  # Ecto before 3.15 built a join's `on` as a `QueryExpr`.
  defp join_condition(%JoinExpr{}, query) do
    raise Ecto.QueryError,
      query: query,
      message: "the join condition is not a BooleanExpr"
  end

  defp join_on(:cross, true, _sources, _query), do: []

  defp join_on(_qual, expression, sources, query), do: [" ON " | expr(expression, sources, query)]

  defp join_qual(:inner, _), do: " INNER JOIN "
  defp join_qual(:left, _), do: " LEFT OUTER JOIN "
  defp join_qual(:right, _), do: " RIGHT OUTER JOIN "
  defp join_qual(:full, _), do: " FULL OUTER JOIN "
  defp join_qual(:cross, _), do: " CROSS JOIN "

  defp join_qual(mode, query) do
    raise Ecto.QueryError,
      query: query,
      message: "join `#{inspect(mode)}` not supported by SQLite"
  end

  defp where(%{wheres: wheres} = query, sources) do
    boolean(" WHERE ", wheres, sources, query)
  end

  defp update_where(query, [], sources), do: where(query, sources)

  defp update_where(%{wheres: []} = query, join_wheres, sources) do
    boolean(" WHERE ", join_wheres, sources, query)
  end

  defp update_where(%{wheres: wheres} = query, join_wheres, sources) do
    [
      boolean(" WHERE ", join_wheres, sources, query),
      boolean(" AND (", wheres, sources, query),
      ?)
    ]
  end

  defp having(%{havings: havings} = query, sources) do
    boolean(" HAVING ", havings, sources, query)
  end

  defp group_by(%{group_bys: []}, _sources), do: []

  defp group_by(%{group_bys: group_bys} = query, sources) do
    [
      " GROUP BY "
      | Enum.map_intersperse(group_bys, ", ", fn %ByExpr{expr: expression} ->
          Enum.map_intersperse(expression, ", ", &top_level_expr(&1, sources, query))
        end)
    ]
  end

  defp window(%{windows: []}, _sources), do: []

  defp window(%{windows: windows} = query, sources) do
    [
      " WINDOW "
      | Enum.map_intersperse(windows, ", ", fn {name, %{expr: kw}} ->
          [quote_name(name), " AS " | window_exprs(kw, sources, query)]
        end)
    ]
  end

  defp window_exprs(kw, sources, query) do
    [?(, Enum.map_intersperse(kw, ?\s, &window_expr(&1, sources, query)), ?)]
  end

  defp window_expr({:partition_by, fields}, sources, query) do
    ["PARTITION BY " | Enum.map_intersperse(fields, ", ", &expr(&1, sources, query))]
  end

  defp window_expr({:order_by, fields}, sources, query) do
    [
      "ORDER BY "
      | Enum.map_intersperse(fields, ", ", &order_by_expr(&1, sources, query))
    ]
  end

  defp window_expr({:frame, {:fragment, _, _} = fragment}, sources, query) do
    expr(fragment, sources, query)
  end

  defp window_expr({key, _}, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "window expression `#{inspect(key)}` is not supported by SQLite"
  end

  defp order_by(%{order_bys: []}, _sources), do: []

  defp order_by(%{order_bys: order_bys} = query, sources) do
    order_bys = Enum.flat_map(order_bys, & &1.expr)

    [
      " ORDER BY "
      | Enum.map_intersperse(order_bys, ", ", &order_by_expr(&1, sources, query))
    ]
  end

  defp order_by_expr({dir, expression}, sources, query) do
    [top_level_expr(expression, sources, query) | order_dir_suffix(dir, query)]
  end

  defp order_dir_suffix(:asc, _query), do: []
  defp order_dir_suffix(:asc_nulls_last, _query), do: [" ASC NULLS LAST"]
  defp order_dir_suffix(:asc_nulls_first, _query), do: [" ASC NULLS FIRST"]
  defp order_dir_suffix(:desc, _query), do: [" DESC"]
  defp order_dir_suffix(:desc_nulls_last, _query), do: [" DESC NULLS LAST"]
  defp order_dir_suffix(:desc_nulls_first, _query), do: [" DESC NULLS FIRST"]

  defp order_dir_suffix(dir, query) do
    raise Ecto.QueryError,
      query: query,
      message: "#{dir} is not supported in ORDER BY in SQLite"
  end

  defp limit(%{limit: nil, offset: nil}, _sources), do: []

  # SQLite's grammar has no bare OFFSET — a LIMIT must precede it. LIMIT -1
  # imposes no row cap, so OFFSET still skips the leading rows.
  defp limit(%{limit: nil}, _sources), do: " LIMIT -1"

  defp limit(%{limit: %{expr: expression}} = query, sources) do
    [" LIMIT " | expr(expression, sources, query)]
  end

  defp offset(%{offset: nil}, _sources), do: []

  defp offset(%{offset: %QueryExpr{expr: expression}} = query, sources) do
    [" OFFSET " | expr(expression, sources, query)]
  end

  # SQLite gives a trailing ORDER BY or LIMIT to the whole compound and takes no parentheses.
  defp combinations(%{combinations: combinations}, as_prefix) do
    Enum.map(combinations, fn combination ->
      [keyword, sql] = combination(combination, as_prefix)
      [keyword, if(plain_operand?(combination), do: sql, else: ["SELECT * FROM (", sql, ?)])]
    end)
  end

  defp plain_operand?({operator, operand}) do
    match?(%{order_bys: [], limit: nil, offset: nil}, operand) and
      not match?(%{with_ctes: %{queries: [_ | _]}}, operand) and
      not match?(%{distinct: %{expr: [_ | _]}}, operand) and
      Enum.all?(operand.combinations, fn {nested, _operand} ->
        nested == operator and operator != :except
      end)
  end

  defp combination({:union, query}, as_prefix), do: [" UNION ", all(query, as_prefix)]

  defp combination({:union_all, query}, as_prefix), do: [" UNION ALL ", all(query, as_prefix)]

  defp combination({:except, query}, as_prefix), do: [" EXCEPT ", all(query, as_prefix)]

  defp combination({:intersect, query}, as_prefix), do: [" INTERSECT ", all(query, as_prefix)]

  defp combination({:except_all, query}, _) do
    raise Ecto.QueryError,
      query: query,
      message: "SQLite does not support EXCEPT ALL"
  end

  defp combination({:intersect_all, query}, _) do
    raise Ecto.QueryError,
      query: query,
      message: "SQLite does not INTERSECT ALL"
  end

  defp boolean(_name, [], _sources, _query), do: []

  defp boolean(name, [%{expr: expression, op: op} | query_exprs], sources, query) do
    [
      name,
      Enum.reduce(query_exprs, {op, paren_expr(expression, sources, query)}, fn
        %BooleanExpr{expr: expression, op: op}, {op, acc} ->
          {op, [acc, operator_to_boolean(op) | paren_expr(expression, sources, query)]}

        %BooleanExpr{expr: expression, op: op}, {_, acc} ->
          {op,
           [
             ?(,
             acc,
             ?),
             operator_to_boolean(op) | paren_expr(expression, sources, query)
           ]}
      end)
      |> elem(1)
    ]
  end

  defp operator_to_boolean(:and), do: " AND "
  defp operator_to_boolean(:or), do: " OR "

  defp parens_for_select([first_expr | _] = expression) do
    if is_binary(first_expr) and String.match?(first_expr, ~r/^\s*select/i) do
      [?(, expression, ?)]
    else
      expression
    end
  end

  defp paren_expr(expression, sources, query) do
    [?(, expr(expression, sources, query), ?)]
  end

  defp top_level_expr(%Ecto.SubQuery{query: query}, sources, parent_query) do
    combinations =
      Enum.map(query.combinations, fn {type, combination_query} ->
        {type, put_in(combination_query.aliases[@parent_as], {parent_query, sources})}
      end)

    query = put_in(query.combinations, combinations)
    query = put_in(query.aliases[@parent_as], {parent_query, sources})
    [all(query, subquery_as_prefix(sources))]
  end

  defp top_level_expr(other, sources, parent_query) do
    expr(other, sources, parent_query)
  end

  # SQLite's ?N form pins each placeholder to its absolute position in the
  # planner's parameter list, making SQL clause order irrelevant to binding —
  # a prerequisite for rewrites that reorder clauses (DISTINCT ON).
  defp expr({:^, [], [ix]}, _sources, _query) do
    [??, Integer.to_string(ix + 1)]
  end

  # SQLite's RETURNING knows only the written table, and not by its alias.
  defp expr({{:., _, [{:parent_as, _, [{:&, _, [_idx]}]}, field]}, _, []}, _sources, %{
         returning: true
       })
       when is_atom(field) do
    quote_name(field)
  end

  defp expr({{:., _, [{:&, _, [0]}, field]}, _, []}, _sources, %{returning: true})
       when is_atom(field) or is_binary(field) do
    quote_name(field)
  end

  defp expr({{:., _, [{:&, _, [idx]}, field]}, _, []}, _sources, %{returning: true} = query)
       when idx > 0 do
    raise Ecto.QueryError,
      query: query,
      message:
        "SQLite's RETURNING names only the written table, so `select` cannot return " <>
          "the field #{inspect(field)} of a joined source"
  end

  defp expr({{:., _, [{:parent_as, _, [as]}, field]}, _, []}, _sources, query)
       when is_atom(field) or is_binary(field) do
    {ix, sources} = get_parent_sources_ix(query, as)
    {_, name, _} = elem(sources, ix)
    [name, ?. | quote_name(field)]
  end

  defp expr({{:., _, [{:&, _, [idx]}, field]}, _, []}, sources, _query)
       when is_atom(field) or is_binary(field) do
    {_, name, _} = elem(sources, idx)
    [name, ?. | quote_name(field)]
  end

  defp expr({:&, _, [idx]}, sources, _query) do
    {_, source, _} = elem(sources, idx)
    source
  end

  defp expr({:in, _, [_left, "[]"]}, _sources, _query) do
    "0"
  end

  defp expr({:in, _, [_left, []]}, _sources, _query) do
    "0"
  end

  defp expr({:in, _, [left, right]}, sources, query) when is_list(right) do
    args = Enum.map_intersperse(right, ?,, &expr(&1, sources, query))
    [maybe_paren(left, sources, query), " IN (", args, ?)]
  end

  defp expr({:in, _, [_, {:^, _, [_, 0]}]}, _sources, _query) do
    "0"
  end

  defp expr({:in, _, [left, {:^, _, [ix, len]}]}, sources, query) do
    args = Enum.map_intersperse(ix..(ix + len - 1), ?,, &[??, Integer.to_string(&1 + 1)])
    [maybe_paren(left, sources, query), " IN (", args, ?)]
  end

  defp expr({:in, _, [left, %Ecto.SubQuery{} = subquery]}, sources, query) do
    [maybe_paren(left, sources, query), " IN ", expr(subquery, sources, query)]
  end

  # The right side is a JSON-encoded array parameter, so it is unrolled with JSON_EACH.
  defp expr({:in, _, [left, right]}, sources, query) do
    [
      maybe_paren(left, sources, query),
      " IN (SELECT value FROM JSON_EACH(",
      expr(right, sources, query),
      ?),
      ?)
    ]
  end

  defp expr({:is_nil, _, [arg]}, sources, query) do
    [maybe_paren(arg, sources, query), " IS NULL"]
  end

  defp expr({:not, _, [expression]}, sources, query) do
    ["NOT (", expr(expression, sources, query), ?)]
  end

  defp expr({:filter, _, [agg, filter]}, sources, query) do
    aggregate = expr(agg, sources, query)
    [aggregate, " FILTER (WHERE ", expr(filter, sources, query), ?)]
  end

  defp expr(%Ecto.SubQuery{query: query}, sources, parent_query) do
    combinations =
      Enum.map(query.combinations, fn {type, combination_query} ->
        {type, put_in(combination_query.aliases[@parent_as], {parent_query, sources})}
      end)

    query = put_in(query.combinations, combinations)
    query = put_in(query.aliases[@parent_as], {parent_query, sources})
    [?(, all(query, subquery_as_prefix(sources)), ?)]
  end

  defp expr({:fragment, [{:column_names, columns} | _], _parts}, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message:
        "SQLite cannot rename a fragment's columns, so `columns: #{inspect(columns)}` " <>
          "is not supported. Please name the columns inside the fragment"
  end

  defp expr({:fragment, _, [kw]}, _sources, query) when is_list(kw) or tuple_size(kw) == 3 do
    raise Ecto.QueryError,
      query: query,
      message: "SQLite adapter does not support keyword or interpolated fragments"
  end

  defp expr({:fragment, _, parts}, sources, query) do
    fragment_expr(parts, sources, query)
  end

  defp expr({{:fragment, _, _} = fragment, schema}, sources, query) when is_atom(schema) do
    expr(fragment, sources, query)
  end

  defp expr({:values, _, [types, idx, num_rows]}, _, _query) do
    [?(, values_list(types, idx + 1, num_rows), ?)]
  end

  defp expr({:identifier, _, [literal]}, _sources, _query) do
    quote_name(literal)
  end

  defp expr({:splice, _, [{:^, _, [ix, length]}]}, _sources, _query) do
    Enum.map_intersperse(ix..(ix + length - 1), ?,, &[??, Integer.to_string(&1 + 1)])
  end

  defp expr({:selected_as, _, [name]}, _sources, _query) do
    [quote_name(name)]
  end

  # The result must compare byte-wise against the stored text form
  # (space separator, no designator, six fractional digits).
  defp expr({:datetime_add, _, [datetime, count, interval]}, sources, query) do
    [
      "CAST (",
      "strftime('%Y-%m-%d %H:%M:%f000'",
      ",",
      expr(datetime, sources, query),
      ",",
      interval(count, interval, sources, query),
      ") AS TEXT)"
    ]
  end

  defp expr({:date_add, _, [date, count, interval]}, sources, query) do
    [
      "CAST (",
      "strftime('%Y-%m-%d'",
      ",",
      expr(date, sources, query),
      ",",
      interval(count, interval, sources, query),
      ") AS TEXT)"
    ]
  end

  defp expr({:ilike, _, [_, _]}, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "ilike is not supported by SQLite"
  end

  defp expr({:over, _, [agg, name]}, sources, query) when is_atom(name) do
    [expr(agg, sources, query), " OVER " | quote_name(name)]
  end

  defp expr({:over, _, [agg, kw]}, sources, query) do
    [expr(agg, sources, query), " OVER " | window_exprs(kw, sources, query)]
  end

  defp expr({:{}, _, elems}, sources, query) do
    [?(, Enum.map_intersperse(elems, ?,, &expr(&1, sources, query)), ?)]
  end

  defp expr({:count, _, []}, _sources, _query), do: "count(*)"

  defp expr({:count, _, [expr, :distinct]}, sources, query) do
    ["count(distinct ", expr(expr, sources, query), ")"]
  end

  defp expr({:count, _, [{:&, _, [_]}]}, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "The argument to `count/1` must be a column in SQLite"
  end

  defp expr({:json_extract_path, _, [expr, path]}, sources, query) do
    if Enum.all?(path, fn seg -> is_binary(seg) or is_integer(seg) end) do
      path =
        Enum.map(path, fn
          binary when is_binary(binary) ->
            [?., ?", escape_json_key(binary), ?"]

          integer when is_integer(integer) ->
            "[#{integer}]"
        end)

      ["json_extract(", expr(expr, sources, query), ", '$", path, "')"]
    else
      [
        "json_extract(",
        expr(expr, sources, query),
        ", ",
        dynamic_json_path(path, sources, query),
        ")"
      ]
    end
  end

  defp expr({:exists, _, [subquery]}, sources, query) do
    ["exists", expr(subquery, sources, query)]
  end

  defp expr({fun, _, args}, sources, query) when is_atom(fun) and is_list(args) do
    {modifier, args} =
      case args do
        [_rest, :distinct] ->
          raise Ecto.QueryError,
            query: query,
            message: "Distinct not supported in expressions"

        _ ->
          {[], args}
      end

    case handle_call(fun, length(args)) do
      {:binary_op, op} ->
        [left, right] = args
        [maybe_paren(left, sources, query), op | maybe_paren(right, sources, query)]

      {:fun, fun} ->
        [
          fun,
          ?(,
          modifier,
          Enum.map_intersperse(args, ", ", &expr(&1, sources, query)),
          ?)
        ]
    end
  end

  defp expr(list, _sources, query) when is_list(list) do
    raise Ecto.QueryError,
      query: query,
      message: "Array literals are not supported by SQLite"
  end

  # A zero is storable at every exponent, and writing one out costs a
  # character per exponent step — 100002 of them for `0E-100000` — so the
  # literal is the digit, not the written-out form. A non-finite decimal
  # carries `:NaN` or `:inf` as its coefficient, so this matches true zeros
  # only and the clause below still refuses those.
  defp expr(%Decimal{coef: 0}, _sources, _query), do: "0"

  # A decimal that lands in expression position is written straight into the
  # SQL as a numeric literal, so it must clear the same precision guard the
  # parameter path uses — otherwise this is a second path into the storage
  # rounding the guard exists to refuse. There is no parameter position to
  # report for an inlined value. The print limit is lifted because a value
  # the guard accepts can still be wide: ten written as 10^7000 * 10^-6999 is
  # 7002 characters.
  defp expr(%Decimal{} = decimal, _sources, _query) do
    case XqliteEcto3.DecimalPrecision.bind_form(decimal) do
      {:error, reason} ->
        raise XqliteEcto3.DecimalPrecisionError, value: decimal, index: nil, reason: reason

      _exact_form ->
        Decimal.to_string(decimal, :normal, max_digits: :infinity)
    end
  end

  defp expr(%Ecto.Query.Tagged{value: binary, type: :binary}, _sources, _query)
       when is_binary(binary) do
    hex = Base.encode16(binary, case: :lower)

    if String.valid?(binary) do
      # xqlite NIF binds valid-UTF8 binaries as TEXT. SQLite distinguishes
      # TEXT from BLOB in comparisons, so the inline literal must match the
      # stored type. CAST(x'…' AS TEXT) produces a TEXT value.
      ["CAST(x'", hex, "' AS TEXT)"]
    else
      [?x, ?', hex, ?']
    end
  end

  # A bound binary already carries its storage class (TEXT when valid
  # UTF-8, BLOB otherwise); a CAST AS BLOB would never match a TEXT row.
  defp expr(%Ecto.Query.Tagged{value: other, type: :binary}, sources, query) do
    maybe_paren(other, sources, query)
  end

  # :binary_id and :uuid query-param Tagged values share the same storage
  # config. When :string, wrap in CAST so the inline literal matches the
  # TEXT column's type for comparisons; when :binary, emit bare.
  defp expr(%Ecto.Query.Tagged{value: expr, type: type}, sources, query)
       when type in [:binary_id, :uuid] do
    case XqliteEcto3.binary_id_storage() do
      :string ->
        ["CAST(", expr(expr, sources, query), " AS ", column_type(:string, query), ?)]

      :binary ->
        [maybe_paren(expr, sources, query)]
    end
  end

  # NUMERIC, not REAL: a REAL cast rounds an integer-exact decimal past
  # 2^53 through float64 — the same rule the DDL side applies to
  # :decimal columns.
  defp expr(%Ecto.Query.Tagged{value: other, type: :decimal}, sources, query) do
    ["CAST(", expr(other, sources, query), " AS NUMERIC)"]
  end

  defp expr(%Ecto.Query.Tagged{value: other, type: :float}, sources, query) do
    ["CAST(", expr(other, sources, query), " AS REAL)"]
  end

  defp expr(%Ecto.Query.Tagged{value: other, type: type}, sources, query) do
    ["CAST(", expr(other, sources, query), " AS ", column_type(type, query), ?)]
  end

  defp expr(nil, _sources, _query), do: "NULL"
  defp expr(true, _sources, _query), do: "1"
  defp expr(false, _sources, _query), do: "0"

  defp expr(literal, _sources, _query) when is_binary(literal) do
    [?', escape_string(literal), ?']
  end

  defp expr(literal, _sources, _query) when is_integer(literal) do
    Integer.to_string(literal)
  end

  defp expr(literal, _sources, _query) when is_float(literal) do
    ["CAST(", Float.to_string(literal), " AS REAL)"]
  end

  # A UUID written straight into a query under :binary storage reaches this
  # point as the dumper's BLOB parameter, which Ecto's own "please
  # interpolate" check misses because it tests for a binary. Saying the same
  # thing here keeps both storage settings refusing a literal alike.
  defp expr(%Xqlite.Blob{}, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "cannot inline a BLOB value, please interpolate (using ^) instead"
  end

  defp expr(expr, _sources, query) do
    raise Ecto.QueryError,
      query: query,
      message: "unsupported expression #{inspect(expr)}"
  end

  defp values_list(types, idx, num_rows) do
    rows = :lists.seq(1, num_rows, 1)

    col_names =
      Enum.map_intersperse(Enum.with_index(types), ", ", fn {{k, _v}, i} ->
        ["column", Integer.to_string(i + 1), " AS ", quote_name(k)]
      end)

    [
      "SELECT ",
      col_names,
      " FROM (VALUES ",
      intersperse_reduce(rows, ?,, idx, fn _, idx ->
        {value, idx} = values_expr(types, idx)
        {[?(, value, ?)], idx}
      end)
      |> elem(0),
      ")"
    ]
  end

  defp values_expr(types, idx) do
    intersperse_reduce(types, ?,, idx, fn _type, idx ->
      {[??, Integer.to_string(idx)], idx + 1}
    end)
  end

  # SQLite's strftime %f is millisecond-precision (3 decimals), so microsecond
  # arithmetic rounds to the nearest millisecond. We still emit the modifier
  # as fractional seconds so datetime_add/3 calls with "microsecond" don't
  # raise. For tests comparing against microsecond-exact values the rounding
  # is visible; non-arithmetic round-trips via TEXT storage keep full
  # precision.
  defp interval(count, "microsecond", sources, query) do
    "(#{maybe_paren(count, sources, query)} / 1000000.0) || ' seconds'"
  end

  defp interval(count, "millisecond", sources, query) do
    "(#{maybe_paren(count, sources, query)} / 1000.0) || ' seconds'"
  end

  defp interval(count, "week", sources, query) do
    "(#{maybe_paren(count, sources, query)} * 7) || ' days'"
  end

  defp interval(count, interval, sources, query) do
    "#{maybe_paren(count, sources, query)} || ' #{interval}'"
  end

  defp maybe_paren({op, _, [_, _]} = expression, sources, query) when op in @binary_ops do
    paren_expr(expression, sources, query)
  end

  defp maybe_paren({:is_nil, _, [_]} = expression, sources, query) do
    paren_expr(expression, sources, query)
  end

  defp maybe_paren({:not, _, [_]} = expression, sources, query) do
    paren_expr(expression, sources, query)
  end

  defp maybe_paren({:in, _, [_, _]} = expression, sources, query) do
    paren_expr(expression, sources, query)
  end

  defp maybe_paren(expression, sources, query) do
    expr(expression, sources, query)
  end

  defp create_names(%{sources: sources}, as_prefix) do
    create_names(sources, 0, tuple_size(sources), as_prefix) |> List.to_tuple()
  end

  defp create_names(sources, pos, limit, as_prefix) when pos < limit do
    [
      create_name(sources, pos, as_prefix)
      | create_names(sources, pos + 1, limit, as_prefix)
    ]
  end

  defp create_names(_sources, pos, pos, as_prefix) do
    [as_prefix]
  end

  defp subquery_as_prefix(sources) do
    [?s | :erlang.element(tuple_size(sources), sources)]
  end

  defp create_name(sources, pos, as_prefix) do
    case elem(sources, pos) do
      {:fragment, _, _} ->
        {nil, as_prefix ++ [?f, Integer.to_string(pos)], nil}

      {{:fragment, _, _}, schema, _} ->
        {nil, as_prefix ++ [?f, Integer.to_string(pos)], schema}

      {:values, _, _} ->
        {nil, as_prefix ++ [?v, Integer.to_string(pos)], nil}

      {table, schema, prefix} ->
        name = as_prefix ++ [create_alias(table), Integer.to_string(pos)]
        {quote_table(prefix, table), name, schema}

      %Ecto.SubQuery{} ->
        {nil, as_prefix ++ [?s, Integer.to_string(pos)], nil}
    end
  end

  defp create_alias(<<first, _rest::binary>>) when first in ?a..?z when first in ?A..?Z do
    first
  end

  defp create_alias(_) do
    ?t
  end

  defp column_definitions(table, columns) do
    Enum.map_intersperse(columns, ", ", &column_definition(table, &1))
  end

  defp column_definition(table, {:add, name, %Reference{} = ref, opts}) do
    [
      quote_name(name),
      ?\s,
      column_type(ref.type, opts),
      column_options(table, name, ref.type, opts),
      reference_expr(ref, table, name)
    ]
  end

  defp column_definition(table, {:add, name, type, opts}) do
    [
      quote_name(name),
      ?\s,
      column_type(type, opts),
      column_options(table, name, type, opts)
    ]
  end

  defp column_change(table, {:add, name, %Reference{} = ref, opts}) do
    [
      "ADD COLUMN ",
      quote_name(name),
      ?\s,
      column_type(ref.type, opts),
      column_options(table, name, ref.type, opts),
      reference_expr(ref, table, name)
    ]
  end

  defp column_change(table, {:add, name, type, opts}) do
    [
      "ADD COLUMN ",
      quote_name(name),
      ?\s,
      column_type(type, opts),
      column_options(table, name, type, opts)
    ]
  end

  defp column_change(_table, {:modify, _name, _type, _opts}) do
    raise ArgumentError, "ALTER COLUMN not supported by SQLite"
  end

  defp column_change(table, {:remove, name, _type, _opts}) do
    column_change(table, {:remove, name})
  end

  defp column_change(_table, {:remove, name}) do
    [
      "DROP COLUMN ",
      quote_name(name)
    ]
  end

  defp column_change(_table, _) do
    raise ArgumentError, "Not supported by SQLite"
  end

  defp column_options(table, name, type, opts) do
    default = Keyword.fetch(opts, :default)
    null = Keyword.get(opts, :null)
    pk = table.primary_key != :composite and Keyword.get(opts, :primary_key, false)
    collation = Keyword.get(opts, :collation)
    generated = Keyword.get(opts, :generated)

    [
      generated_expr(generated),
      default_expr(default, name, type),
      null_expr(null),
      collate_expr(collation),
      pk_expr(pk, type)
    ]
  end

  defp generated_expr(nil), do: []
  defp generated_expr(clause) when is_binary(clause), do: [?\s, clause]

  defp collate_expr(nil), do: []
  defp collate_expr(name), do: [" COLLATE ", quote_name(name)]

  defp null_expr(false), do: " NOT NULL"
  defp null_expr(true), do: " NULL"
  defp null_expr(_), do: []

  defp default_expr({:ok, nil}, _name, _type) do
    " DEFAULT NULL"
  end

  defp default_expr({:ok, literal}, _name, _type) when is_binary(literal) do
    [" DEFAULT '", escape_string(literal), ?']
  end

  defp default_expr({:ok, literal}, _name, _type)
       when is_number(literal) or is_boolean(literal) do
    [" DEFAULT ", to_string(literal)]
  end

  defp default_expr({:ok, {:fragment, expression}}, _name, _type) do
    [" DEFAULT ", expression]
  end

  defp default_expr({:ok, value}, name, type)
       when (is_map(value) and not is_struct(value)) or is_list(value) do
    expression = json_default(value, column: name, type: type)

    [" DEFAULT ('", escape_string(expression), "')"]
  end

  defp default_expr(:error, _name, _type), do: []

  # A struct, an atom, a tuple that is not a fragment, a bitstring that is
  # not a whole number of bytes: none of them has a literal form SQLite can
  # store, so the migration is refused here rather than writing a default
  # that reads back as something else.
  defp default_expr({:ok, value}, name, type) do
    unsupported_default!(value, :unsupported_shape, column: name, type: type)
  end

  defp index_expr({direction, column}),
    do: [index_expr(column) | order_dir_suffix(direction, nil)]

  defp index_expr(literal) when is_binary(literal), do: literal
  defp index_expr(literal), do: quote_name(literal)

  defp pk_expr(true, type) when type in [:serial, :bigserial], do: " PRIMARY KEY AUTOINCREMENT"

  defp pk_expr(true, _), do: " PRIMARY KEY"
  defp pk_expr(_, _), do: []

  defp options_expr(nil), do: []

  defp options_expr(options) when is_list(options) do
    raise ArgumentError, "SQLite adapter does not support keyword lists in :options"
  end

  defp options_expr(options), do: [?\s, to_string(options)]

  # composite FK is handled at table level
  defp reference_expr(%Reference{with: [_ | _]}, _table, _name), do: []

  defp reference_expr(%Reference{} = ref, table, name) do
    [
      " CONSTRAINT ",
      reference_name(ref, table, name),
      " REFERENCES ",
      quote_table(ref.prefix || table.prefix, ref.table),
      ?(,
      quote_name(ref.column),
      ?),
      reference_on_delete(ref.on_delete),
      reference_on_update(ref.on_update)
    ]
  end

  defp reference_name(%Reference{name: nil}, table, column) do
    quote_name("#{table.name}_#{column}_fkey")
  end

  defp reference_name(%Reference{name: name}, _table, _column) do
    quote_name(name)
  end

  defp reference_on_delete(:nilify_all), do: " ON DELETE SET NULL"
  defp reference_on_delete(:default_all), do: " ON DELETE SET DEFAULT"
  defp reference_on_delete(:delete_all), do: " ON DELETE CASCADE"
  defp reference_on_delete(:restrict), do: " ON DELETE RESTRICT"

  # SQLite applies ON DELETE SET NULL / SET DEFAULT to every column of the
  # foreign key — there is no syntax to nilify only a subset. Emitting a bare
  # FK (dropping the action) would silently ignore what the migration asked
  # for, so refuse loudly and point at the whole-key equivalents.
  defp reference_on_delete({option, columns})
       when option in [:nilify, :default] and is_list(columns) do
    raise ArgumentError,
          "SQLite does not support column-list ON DELETE (got #{inspect({option, columns})}). " <>
            "It applies the action to all foreign-key columns — use on_delete: :nilify_all " <>
            "or :default_all instead."
  end

  defp reference_on_delete(_), do: []

  defp reference_on_update(:nilify_all), do: " ON UPDATE SET NULL"
  defp reference_on_update(:default_all), do: " ON UPDATE SET DEFAULT"
  defp reference_on_update(:update_all), do: " ON UPDATE CASCADE"
  defp reference_on_update(:restrict), do: " ON UPDATE RESTRICT"
  defp reference_on_update(_), do: []

  defp returning(%{select: nil}, _sources), do: []

  defp returning(%{select: %{fields: fields}} = query, sources) do
    [
      " RETURNING " | select_fields(fields, sources, Map.put(query, :returning, true))
    ]
  end

  defp returning([]), do: []

  defp returning({:unsafe_fragment, fragment}) do
    [" RETURNING ", fragment]
  end

  defp returning(returning) do
    [
      " RETURNING " | quote_names(returning)
    ]
  end

  defp modifiers_expr(%Table{modifiers: nil}), do: []

  defp modifiers_expr(%Table{modifiers: modifiers}) when is_binary(modifiers),
    do: [modifiers, ?\s]

  defp modifiers_expr(%Table{modifiers: other}) do
    raise ArgumentError,
          "SQLite adapter expects :modifiers to be a string or nil, got #{inspect(other)}"
  end

  defp composite_pk_definition(%Table{} = table, columns) do
    pks =
      Enum.reduce(columns, [], fn {_, name, _, opts}, pk_acc ->
        case Keyword.get(opts, :primary_key, false) do
          true -> [name | pk_acc]
          false -> pk_acc
        end
      end)

    if length(pks) > 1 do
      composite_pk_expr = pks |> Enum.reverse() |> Enum.map_join(",", &quote_name/1)

      {
        %{table | primary_key: :composite},
        ", PRIMARY KEY (" <> composite_pk_expr <> ")"
      }
    else
      {table, ""}
    end
  end

  defp composite_fk_definitions(%Table{} = table, columns) do
    composite_fk_cols =
      columns
      |> Enum.filter(fn c ->
        case c do
          {_op, _name, %Reference{with: [_ | _]}, _opts} -> true
          _ -> false
        end
      end)

    Enum.map(composite_fk_cols, &composite_fk_definition(table, &1))
  end

  defp composite_fk_definition(table, {_op, name, ref, _opts}) do
    {current_columns, reference_columns} = Enum.unzip([{name, ref.column} | ref.with])

    [
      ", FOREIGN KEY (",
      quote_names(current_columns),
      ") REFERENCES ",
      quote_table(ref.prefix || table.prefix, ref.table),
      ?(,
      quote_names(reference_columns),
      ?),
      reference_on_delete(ref.on_delete),
      reference_on_update(ref.on_update)
    ]
  end

  defp fragment_expr(parts, sources, query) do
    parts
    |> Enum.map(fn
      {:raw, part} -> part
      {:expr, expression} -> maybe_paren(expression, sources, query)
    end)
    |> parens_for_select()
  end

  defp get_source(query, sources, ix, source) do
    {expression, name, _schema} = elem(sources, ix)
    {expression || expr(source, sources, query), name}
  end

  defp get_parent_sources_ix(query, as) do
    case query.aliases[@parent_as] do
      {%{aliases: %{^as => ix}}, sources} -> {ix, sources}
      {%{} = parent, _sources} -> get_parent_sources_ix(parent, as)
    end
  end

  defp quote_names(names), do: Enum.map_intersperse(names, ?,, &quote_name/1)

  @doc false
  def quote_name(name), do: quote_entity(name)

  @doc false
  def quote_table(table), do: quote_entity(table)

  defp quote_table(nil, name), do: quote_entity(name)

  defp quote_table(prefix, _name) when is_atom(prefix) or is_binary(prefix) do
    raise ArgumentError, "SQLite does not support table prefixes"
  end

  defp quote_table(_, name), do: quote_entity(name)

  defp quote_entity(val) when is_atom(val) do
    quote_entity(Atom.to_string(val))
  end

  defp quote_entity(val), do: [[?", escape_identifier(val), ?"]]

  # A double-quoted SQL identifier escapes an embedded quote by doubling it.
  # Without this a name carrying a `"` (e.g. a runtime `identifier(^value)`
  # fragment) breaks out of the quotes and injects arbitrary SQL.
  defp escape_identifier(value) when is_binary(value) do
    :binary.replace(value, "\"", "\"\"", [:global])
  end

  defp intersperse_reduce(list, separator, user_acc, reducer, acc \\ [])

  defp intersperse_reduce([], _separator, user_acc, _reducer, acc), do: {acc, user_acc}

  defp intersperse_reduce([item], _separator, user_acc, reducer, acc) do
    {item, user_acc} = reducer.(item, user_acc)
    {[acc | item], user_acc}
  end

  defp intersperse_reduce([item | rest], separator, user_acc, reducer, acc) do
    {item, user_acc} = reducer.(item, user_acc)
    intersperse_reduce(rest, separator, user_acc, reducer, [acc, item, separator])
  end

  defp if_do(condition, value) do
    if condition, do: value, else: []
  end

  # A SQLite string literal escapes only the single quote (by doubling it).
  # Backslash is an ordinary character — doubling it corrupts the value, so
  # a literal `a\b` must emit as `'a\b'`, never `'a\\b'`.
  defp escape_string(value) when is_binary(value) do
    :binary.replace(value, "'", "''", [:global])
  end

  # JSON-path keys live inside a SQLite string literal AND inside JSON's own
  # double-quoted-key grammar, so they need backslash and double-quote
  # escaping on top of the single-quote escaping.
  defp escape_json_key(value) when is_binary(value) do
    value
    |> escape_string()
    |> :binary.replace("\\", "\\\\", [:global])
    |> :binary.replace("\"", "\\\"", [:global])
  end

  # JSON path with runtime segments (e.g. `o.metadata[o.label]`): built
  # by SQL string concatenation, verified against SQLite's JSON path
  # grammar. Literal segments stay compile-time-escaped string chunks;
  # expression segments dispatch on typeof at runtime — integers index
  # arrays (`[n]`), anything else becomes a quoted object key
  # (`."key"`, dot-safe). A runtime key value is escaped for the JSON5
  # quoted-label grammar at runtime — backslashes doubled, embedded
  # double quotes escaped — via nested `replace()`, so keys containing
  # `\` or `"` resolve to the literal key (mirroring the compile-time
  # `escape_json_key`) instead of silently missing. A NULL segment
  # nulls the whole path, so json_extract returns NULL — graceful. The
  # segment expression appears twice (typeof + value); for column
  # references that is free, and SQLite evaluates deterministically
  # within a statement.
  defp dynamic_json_path(path, sources, query) do
    segments =
      Enum.map(path, fn
        binary when is_binary(binary) ->
          ["'.\"", escape_json_key(binary), "\"'"]

        integer when is_integer(integer) ->
          "'[#{integer}]'"

        ast ->
          seg = expr(ast, sources, query)

          [
            "CASE WHEN typeof(",
            seg,
            ") = 'integer' THEN '[' || ",
            seg,
            " || ']' ELSE '.\"' || replace(replace(",
            seg,
            ", '\\', '\\\\'), '\"', '\\\"') || '\"' END"
          ]
      end)

    Enum.intersperse(["'$'" | segments], " || ")
  end
end
