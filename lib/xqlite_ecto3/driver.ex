defmodule XqliteEcto3.Driver do
  @moduledoc false

  @behaviour DBConnection

  import XqliteEcto3.Telemetry, only: [emit: 3, span_with_stop_metadata: 3]

  alias XqliteEcto3.Cancellation
  alias XqliteNIF, as: NIF

  defstruct [
    :conn,
    :cancel_token,
    :transaction_status,
    :path,
    :savepoint_prefix,
    :stmt_cache,
    savepoint: 0,
    default_transaction_mode: :immediate,
    rich_fk_diagnostics: true,
    diagnostics_budget_ms: 500,
    stmt_cache_size: 50
  ]

  @stmt_batch_size 500

  @default_stream_batch_size 500

  @savepoint_prefix_byte_count 4

  # connect_timeout is enforced by DBConnection around this call. NIF.open is a
  # blocking dirty-NIF call that cannot be interrupted mid-syscall, so the
  # practical effect is limited to slow filesystems (NFS, network mounts).
  # For local files, sqlite3_open returns near-instantly.
  @impl DBConnection
  def connect(opts) do
    database = Keyword.get(opts, :database)
    mode = Keyword.get(opts, :mode, :readwrite)
    busy_timeout = Keyword.get(opts, :busy_timeout, 5_000)
    journal_mode = Keyword.get(opts, :journal_mode, :wal)
    synchronous = Keyword.get(opts, :synchronous, :normal)
    temp_store = Keyword.get(opts, :temp_store, :memory)
    foreign_keys = Keyword.get(opts, :foreign_keys, true)
    trusted_schema = Keyword.get(opts, :trusted_schema, false)
    cache_size = Keyword.get(opts, :cache_size, -64_000)
    auto_vacuum = Keyword.get(opts, :auto_vacuum)
    wal_autocheckpoint = Keyword.get(opts, :wal_autocheckpoint)
    mmap_size = Keyword.get(opts, :mmap_size)
    custom_pragmas = Keyword.get(opts, :custom_pragmas, [])
    default_transaction_mode = Keyword.get(opts, :default_transaction_mode, :immediate)
    statement_cache_size = Keyword.get(opts, :statement_cache_size, 50)
    rich_fk_diagnostics = Keyword.get(opts, :rich_fk_diagnostics, true)
    diagnostics_budget_ms = Keyword.get(opts, :diagnostics_budget_ms, 500)
    hooks = Keyword.get(opts, :hooks, [])
    limits = Keyword.get(opts, :limits, [])

    start_md = %{database: database}

    span_with_stop_metadata [:xqlite_ecto3, :connect], start_md do
      result =
        with {:ok, database} <- validate_database(database),
             {:ok, mode} <- validate_connection_mode(mode),
             {:ok, txn_mode} <- validate_transaction_mode(default_transaction_mode),
             {:ok, stmt_cache_size} <- validate_statement_cache_size(statement_cache_size),
             {:ok, busy_timeout_ms} <- validate_busy_timeout(busy_timeout),
             {:ok, journal_mode} <- validate_journal_mode(journal_mode),
             {:ok, synchronous} <- validate_synchronous(synchronous),
             {:ok, temp_store} <- validate_temp_store(temp_store),
             {:ok, foreign_keys} <- validate_foreign_keys(foreign_keys),
             {:ok, trusted_schema} <- validate_trusted_schema(trusted_schema),
             {:ok, cache_size} <- validate_cache_size(cache_size),
             {:ok, auto_vacuum} <- validate_auto_vacuum(auto_vacuum),
             {:ok, wal_autocheckpoint} <- validate_wal_autocheckpoint(wal_autocheckpoint),
             {:ok, mmap_size} <- validate_mmap_size(mmap_size),
             {:ok, rich_fk_diagnostics} <- validate_rich_fk_diagnostics(rich_fk_diagnostics),
             {:ok, diagnostics_budget_ms} <-
               validate_diagnostics_budget_ms(diagnostics_budget_ms),
             {:ok, hooks} <- validate_hooks(hooks),
             {:ok, limits} <- validate_limits(limits),
             {:ok, cancel_token} <- NIF.create_cancel_token(),
             {:ok, conn} <- open_database(database, mode) do
          # auto_vacuum only sticks while the database file has no pages;
          # journal_mode=wal below writes the header, so this must go first
          # (existing databases additionally need VACUUM — SQLite semantics).
          with :ok <- put_limits(conn, limits),
               # before the other pragmas: journal_mode reads the schema under this setting
               {:ok, _} <- set_pragma(conn, "trusted_schema", trusted_schema),
               {:ok, _} <- set_optional_pragma(conn, "auto_vacuum", writable(auto_vacuum, mode)),
               {:ok, _} <- set_pragma(conn, "busy_timeout", busy_timeout_ms),
               {:ok, _} <-
                 set_optional_pragma(conn, "journal_mode", writable(journal_mode, mode)),
               {:ok, _} <- set_pragma(conn, "foreign_keys", foreign_keys),
               {:ok, _} <- set_pragma(conn, "cache_size", cache_size),
               {:ok, _} <- set_pragma(conn, "synchronous", to_string(synchronous)),
               {:ok, _} <- set_pragma(conn, "temp_store", to_string(temp_store)),
               {:ok, _} <-
                 set_optional_pragma(
                   conn,
                   "wal_autocheckpoint",
                   writable(wal_autocheckpoint, mode)
                 ),
               {:ok, _} <- set_optional_pragma(conn, "mmap_size", mmap_size),
               # user pragmas go last so explicit config wins over every default
               {:ok, _} <- apply_custom_pragmas(conn, custom_pragmas),
               :ok <- register_config_hooks(conn, hooks) do
            {:ok,
             %__MODULE__{
               conn: conn,
               cancel_token: cancel_token,
               transaction_status: :idle,
               path: database,
               savepoint_prefix: random_savepoint_prefix(),
               default_transaction_mode: txn_mode,
               rich_fk_diagnostics: rich_fk_diagnostics,
               diagnostics_budget_ms: diagnostics_budget_ms,
               # Goes when this process ends, even while a caller still runs on the connection.
               stmt_cache: :ets.new(__MODULE__, [:public]),
               stmt_cache_size: stmt_cache_size
             }}
          else
            {:error, reason} ->
              _ = NIF.close(conn)
              {:error, XqliteEcto3.Error.wrap(reason)}
          end
        else
          # DBConnection's connect contract wants {:error, Exception.t()}: with a
          # bare reason, `raise err` in its retry machinery becomes ArgumentError
          # and the real cause is lost.
          {:error, reason} -> {:error, XqliteEcto3.Error.wrap(reason)}
        end

      classify(result, start_md)
    end
  end

  defp validate_database(database) when is_binary(database), do: {:ok, database}
  defp validate_database(other), do: {:error, {:invalid_database, {:database, other}}}

  defp validate_statement_cache_size(size) when is_integer(size) and size >= 0 do
    {:ok, size}
  end

  defp validate_statement_cache_size(other) do
    {:error, {:invalid_statement_cache_size, {:statement_cache_size, other}}}
  end

  # DBConnection spells the transaction mode with the same :mode key this
  # config slot uses for the connection mode; without the dedicated refusal
  # a transaction mode here fails every connect and the caller only ever
  # sees the pool's :queue_timeout.
  defp validate_connection_mode(mode) when mode in [:readwrite, :readonly], do: {:ok, mode}

  defp validate_connection_mode(mode)
       when mode in [:transaction, :savepoint, :deferred, :immediate, :exclusive] do
    {:error, {:transaction_mode_as_connection_mode, {:mode, mode}}}
  end

  defp validate_connection_mode(other), do: {:error, {:invalid_connection_mode, {:mode, other}}}

  defp validate_busy_timeout(:infinity), do: {:ok, 2_147_483_647}

  defp validate_busy_timeout(ms) when is_integer(ms) and ms >= 0 and ms <= 2_147_483_647 do
    {:ok, ms}
  end

  defp validate_busy_timeout(other) do
    {:error, {:invalid_busy_timeout, {:busy_timeout, other}}}
  end

  # SQLite's pragma parser never errors on an unrecognized value — it picks a
  # default instead (`journal_mode: :walk` means DELETE mode,
  # `foreign_keys: :nonsense` means enforcement OFF, orphan rows accepted).
  # Every config value the adapter forwards to a pragma is validated here
  # first; this layer is the only loud one. The URL parser's allowlist
  # produces the same typed values, so both config paths pass. auto_vacuum,
  # wal_autocheckpoint, and mmap_size keep nil as "leave SQLite's default".
  @journal_modes [:delete, :truncate, :persist, :memory, :wal, :off]
  @synchronous_levels [:off, :normal, :full, :extra]
  @temp_stores [:default, :file, :memory]
  @auto_vacuum_modes [:none, :full, :incremental]

  defp validate_journal_mode(mode) when mode in @journal_modes, do: {:ok, mode}
  defp validate_journal_mode(other), do: {:error, {:invalid_journal_mode, {:journal_mode, other}}}

  defp validate_synchronous(level) when level in @synchronous_levels, do: {:ok, level}
  defp validate_synchronous(other), do: {:error, {:invalid_synchronous, {:synchronous, other}}}

  defp validate_temp_store(store) when store in @temp_stores, do: {:ok, store}
  defp validate_temp_store(other), do: {:error, {:invalid_temp_store, {:temp_store, other}}}

  defp validate_foreign_keys(flag) when is_boolean(flag), do: {:ok, flag}
  defp validate_foreign_keys(other), do: {:error, {:invalid_foreign_keys, {:foreign_keys, other}}}

  @doc false
  def validate_trusted_schema(flag) when is_boolean(flag), do: {:ok, flag}

  def validate_trusted_schema(other),
    do: {:error, {:invalid_trusted_schema, {:trusted_schema, other}}}

  defp validate_cache_size(size) when size in -2_147_483_648..2_147_483_647, do: {:ok, size}
  defp validate_cache_size(other), do: {:error, {:invalid_cache_size, {:cache_size, other}}}

  defp validate_auto_vacuum(nil), do: {:ok, nil}
  defp validate_auto_vacuum(mode) when mode in @auto_vacuum_modes, do: {:ok, mode}
  defp validate_auto_vacuum(other), do: {:error, {:invalid_auto_vacuum, {:auto_vacuum, other}}}

  defp validate_wal_autocheckpoint(nil), do: {:ok, nil}

  defp validate_wal_autocheckpoint(pages) when pages in 0..2_147_483_647 do
    {:ok, pages}
  end

  defp validate_wal_autocheckpoint(other),
    do: {:error, {:invalid_wal_autocheckpoint, {:wal_autocheckpoint, other}}}

  defp validate_mmap_size(nil), do: {:ok, nil}
  defp validate_mmap_size(bytes) when bytes in 0..68_719_476_736, do: {:ok, bytes}
  defp validate_mmap_size(other), do: {:error, {:invalid_mmap_size, {:mmap_size, other}}}

  # Not a pragma — a struct pattern match consumes it, so any value other
  # than the atom true silently disabled the feature.
  defp validate_rich_fk_diagnostics(flag) when is_boolean(flag), do: {:ok, flag}

  defp validate_rich_fk_diagnostics(other),
    do: {:error, {:invalid_rich_fk_diagnostics, {:rich_fk_diagnostics, other}}}

  # The wall-clock allowance both error-path diagnoses spend, in
  # milliseconds. Zero switches them off; a negative or non-integer value
  # is refused rather than turned into either extreme by accident.
  defp validate_diagnostics_budget_ms(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}

  defp validate_diagnostics_budget_ms(other) do
    {:error, {:invalid_diagnostics_budget_ms, {:diagnostics_budget_ms, other}}}
  end

  defp validate_hooks(hooks) do
    if is_list(hooks) and not List.improper?(hooks) do
      {:ok, hooks}
    else
      {:error, {:invalid_hooks_config, {:hooks, hooks}}}
    end
  end

  @doc false
  def validate_limits([]), do: {:ok, []}

  # NIF.open takes no options, so xqlite judges them on a connection closed unused.
  def validate_limits(limits) do
    with {:ok, conn} <- Xqlite.open_in_memory(limits: limits),
         judged = put_limits(conn, limits),
         :ok <- NIF.close(conn),
         :ok <- judged,
         do: {:ok, limits}
  end

  # Repo-config hook subscribers: registered NAMES (not pids — config
  # survives restarts, pids don't), resolved at connect time, installed
  # on every pooled connection. Handles are discarded — hooks live and
  # die with the connection.
  @config_hook_kinds [:update, :wal, :commit, :rollback, :progress]

  defp register_config_hooks(conn, hooks) do
    Enum.reduce_while(hooks, :ok, fn entry, :ok ->
      case register_config_hook(conn, entry) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp register_config_hook(conn, {kind, name})
       when kind in @config_hook_kinds and is_atom(name) do
    register_config_hook(conn, {kind, {name, []}})
  end

  defp register_config_hook(conn, {kind, {name, opts}})
       when kind in @config_hook_kinds and is_atom(name) and is_list(opts) do
    with :ok <- validate_hook_opts(kind, opts),
         {:ok, pid} <- resolve_hook_subscriber(name),
         {:ok, _handle} <- register_hook_kind(kind, conn, pid, opts) do
      :ok
    end
  end

  defp register_config_hook(_conn, entry), do: {:error, {:invalid_hook_config, {:hooks, entry}}}

  defp resolve_hook_subscriber(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) ->
        {:ok, pid}

      other when is_nil(other) or is_port(other) ->
        {:error, {:hook_subscriber_not_registered, {:hooks, name}}}
    end
  end

  defp register_hook_kind(:update, conn, pid, opts),
    do: Xqlite.register_update_hook(conn, pid, opts)

  defp register_hook_kind(:wal, conn, pid, opts), do: Xqlite.register_wal_hook(conn, pid, opts)

  defp register_hook_kind(:commit, conn, pid, opts),
    do: Xqlite.register_commit_hook(conn, pid, opts)

  defp register_hook_kind(:rollback, conn, pid, opts),
    do: Xqlite.register_rollback_hook(conn, pid, opts)

  defp register_hook_kind(:progress, conn, pid, opts),
    do: Xqlite.register_progress_hook(conn, pid, opts)

  # A raise out of connect/1 crashes the connection process instead of
  # returning the structured error DBConnection retries with backoff — a
  # misconfigured hook took a whole repo supervision tree down in
  # milliseconds. So every option is judged here, before xqlite sees it.
  defp validate_hook_opts(kind, opts) do
    with true <- Keyword.keyword?(opts),
         [] <- Enum.reject(opts, &hook_option?(kind, &1)),
         [] <- opts -- Keyword.new(opts) do
      :ok
    else
      false -> {:error, {:invalid_hook_config, {:hooks, {kind, opts}}}}
      [refused | _] -> {:error, {:invalid_hook_option, refused}}
    end
  end

  defp hook_option?(_kind, {:tag, tag}), do: is_atom(tag)
  defp hook_option?(:progress, {:every_n, n}), do: n in 1..4_294_967_295
  defp hook_option?(_kind, _option), do: false

  defp validate_transaction_mode(mode) when mode in [:deferred, :immediate, :exclusive] do
    {:ok, mode}
  end

  defp validate_transaction_mode(other) do
    {:error, {:invalid_default_transaction_mode, {:default_transaction_mode, other}}}
  end

  defp open_database(database, :readwrite), do: NIF.open(database)
  defp open_database(database, :readonly), do: NIF.open_readonly(database)

  @doc false
  def put_limits(_conn, []), do: :ok

  def put_limits(conn, [{category, value} | rest]) do
    asked = %{category: category, value: value}

    case Xqlite.put_limit(conn, category, value) do
      {:ok, ^value} -> put_limits(conn, rest)
      {:ok, kept} -> {:error, {:invalid_limit_value, Map.put(asked, :in_force, kept)}}
      {:error, _reason} = error -> error
    end
  end

  # Write-requiring pragmas are skipped on read-only connections: setting
  # journal_mode / auto_vacuum / wal_autocheckpoint needs write access, and
  # checkpointing cannot run on a read-only handle anyway.
  defp writable(value, :readwrite), do: value
  defp writable(_value, :readonly), do: nil

  defp set_pragma(conn, name, value) do
    Xqlite.retry_busy(conn, fn -> NIF.set_pragma(conn, name, value) end)
  end

  defp apply_custom_pragmas(_conn, []), do: {:ok, :done}

  defp apply_custom_pragmas(conn, [{name, value} | rest]) when is_atom(name) or is_binary(name) do
    case set_pragma(conn, to_string(name), value) do
      {:ok, _} -> apply_custom_pragmas(conn, rest)
      {:error, _} = err -> err
    end
  end

  defp apply_custom_pragmas(_conn, [entry | _rest]),
    do: {:error, {:invalid_custom_pragma, {:custom_pragmas, entry}}}

  defp apply_custom_pragmas(_conn, other),
    do: {:error, {:invalid_custom_pragmas, {:custom_pragmas, other}}}

  # Config-optional pragmas: absent means "leave SQLite's default alone",
  # not "apply our own default" — so nil skips the write entirely.
  defp set_optional_pragma(_conn, _name, nil), do: {:ok, :skipped}

  defp set_optional_pragma(conn, name, value) when is_atom(value) and not is_boolean(value) do
    set_pragma(conn, name, to_string(value))
  end

  defp set_optional_pragma(conn, name, value), do: set_pragma(conn, name, value)

  defp random_savepoint_prefix do
    @savepoint_prefix_byte_count
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end

  @impl DBConnection
  def disconnect(err, state) do
    NIF.cancel_operation(state.cancel_token)
    NIF.close(state.conn)
    if :ets.info(state.stmt_cache, :id) != :undefined, do: :ets.delete(state.stmt_cache)

    emit(
      [:xqlite_ecto3, :disconnect],
      %{monotonic_time: XqliteEcto3.Telemetry.monotonic_time()},
      %{conn: state.conn, reason: err}
    )

    :ok
  end

  # DBConnection calls this ONCE per connection, right after connect — not
  # once per pool checkout. So it is the first read of SQLite's transaction
  # state, not a repair pass that runs between clients: keeping the cached
  # flag truthful afterwards belongs to handle_begin/commit/rollback and, for
  # transaction control that arrives as ordinary SQL, to
  # sync_after_transaction_control/2. The savepoint counter starts at 0
  # because we only ever track our own managed savepoint stack.
  @impl DBConnection
  def checkout(state) do
    result =
      case NIF.transaction_status(state.conn) do
        {:ok, true} ->
          {:ok, %{state | transaction_status: :transaction, savepoint: 0}}

        {:ok, false} ->
          {:ok, %{state | transaction_status: :idle, savepoint: 0}}

        {:error, reason} ->
          {:disconnect, XqliteEcto3.Error.wrap(reason), state}
      end

    emit(
      [:xqlite_ecto3, :checkout],
      %{monotonic_time: XqliteEcto3.Telemetry.monotonic_time()},
      %{conn: state.conn}
    )

    result
  end

  @impl DBConnection
  def ping(state) do
    case NIF.query(state.conn, "SELECT 1", []) do
      {:ok, _} -> {:ok, state}
      {:error, reason} -> {:disconnect, XqliteEcto3.Error.wrap(reason), state}
    end
  end

  # Raw BEGIN/COMMIT/ROLLBACK via query bypass handle_begin/commit/rollback,
  # so state.transaction_status drifts. Ask SQLite directly.
  @impl DBConnection
  def handle_status(_opts, state) do
    case NIF.transaction_status(state.conn) do
      {:ok, true} ->
        {:transaction, %{state | transaction_status: :transaction}}

      {:ok, false} ->
        {:idle, %{state | transaction_status: :idle}}

      {:error, _reason} ->
        {:error, state}
    end
  end

  @impl DBConnection
  def handle_begin(opts, state) do
    mode = Keyword.get(opts, :mode, :transaction)
    start_md = %{conn: state.conn, mode: mode}

    span_with_stop_metadata [:xqlite_ecto3, :handle_begin], start_md do
      result =
        case {mode, state.transaction_status} do
          {:savepoint, :transaction} ->
            case NIF.savepoint(state.conn, savepoint_name(state, state.savepoint)) do
              :ok ->
                {:ok, nil, %{state | savepoint: state.savepoint + 1}}

              {:error, reason} ->
                {:disconnect, wrap_transaction_error(reason), state}
            end

          {:savepoint, status} ->
            # A lone SAVEPOINT opens the transaction DEFERRED, silently
            # discarding default_transaction_mode; under write contention the
            # deferred snapshot loses its write with an instant busy error
            # SQLite never routes through the busy handler. Refuse instead.
            {:disconnect,
             %XqliteEcto3.Error{
               type: :savepoint_without_transaction,
               message:
                 "mode: :savepoint with no enclosing transaction open on this connection — " <>
                   "a lone SAVEPOINT runs the transaction :deferred, discarding " <>
                   "default_transaction_mode. Open a top-level transaction first; under " <>
                   "Ecto.Adapters.SQL.Sandbox this state means raw SQL ended the sandbox's " <>
                   "transaction.",
               details: %{mode: :savepoint, transaction_status: status}
             }, state}

          # DBConnection's contract for "this transaction cannot begin
          # because of the transaction status" — the cached flag answers it
          # without a round trip. Ecto.Adapters.SQL.Sandbox turns it into
          # the "a connection was not appropriately rolled back after use"
          # diagnostic; SQLite's own refusal disconnects instead, and the
          # Sandbox silently reconnects on that.
          {_mode, :transaction} ->
            {:transaction, state}

          {_mode, _status} ->
            case begin_mode(mode, state) do
              {:ok, resolved} ->
                case Xqlite.retry_busy(state.conn, fn -> NIF.begin(state.conn, resolved) end) do
                  :ok ->
                    {:ok, nil, %{state | transaction_status: :transaction}}

                  # SQLite starts no transaction when BEGIN loses the lock race,
                  # so the connection is intact and worth keeping.
                  {:error, {tag, _} = reason} when tag in [:database_busy, :database_locked] ->
                    {:error, XqliteEcto3.Error.wrap(reason), state}

                  {:error, reason} ->
                    {:disconnect, wrap_transaction_error(reason), state}
                end

              :invalid ->
                {:disconnect,
                 %XqliteEcto3.Error{
                   type: :invalid_transaction_mode,
                   message: "invalid transaction mode: #{inspect(mode)}",
                   details: %{mode: mode}
                 }, state}
            end
        end

      classify_dbc(result, start_md)
    end
  end

  # `:transaction` is DBConnection's own default marker (no explicit mode
  # given) — it resolves to the connection's configured default. Explicit
  # SQLite modes pass through; `:savepoint` never reaches here.
  defp begin_mode(:transaction, state), do: {:ok, state.default_transaction_mode}

  defp begin_mode(mode, _state) when mode in [:deferred, :immediate, :exclusive] do
    {:ok, mode}
  end

  defp begin_mode(_other, _state), do: :invalid

  @impl DBConnection
  def handle_commit(opts, state) do
    mode = Keyword.get(opts, :mode, :transaction)
    start_md = %{conn: state.conn, mode: mode}

    span_with_stop_metadata [:xqlite_ecto3, :handle_commit], start_md do
      result =
        case mode do
          :savepoint ->
            case savepoint_to_close(state) do
              {:ok, name} -> release_savepoint(name, state)
              {:error, error} -> {:disconnect, error, state}
            end

          _mode ->
            case Xqlite.retry_busy(state.conn, fn -> NIF.commit(state.conn) end) do
              :ok ->
                {:ok, nil, %{state | transaction_status: :idle, savepoint: 0}}

              {:error, reason} ->
                {:disconnect, wrap_commit_error(reason, state), state}
            end
        end

      classify_dbc(result, start_md)
    end
  end

  defp release_savepoint(name, state) do
    case Xqlite.retry_busy(state.conn, fn -> NIF.release_savepoint(state.conn, name) end) do
      :ok -> {:ok, nil, released_savepoint_state(state)}
      {:error, reason} -> {:disconnect, wrap_commit_error(reason, state), state}
    end
  end

  defp wrap_commit_error(:connection_closed, _state), do: closed_connection_error()

  # A COMMIT (or outermost-savepoint RELEASE) that fails on a deferred
  # FK violation leaves the transaction open with the violating rows
  # still present — diagnose by reading them directly, no replay.
  defp wrap_commit_error(reason, %__MODULE__{rich_fk_diagnostics: true} = state) do
    XqliteEcto3.FkDiagnostics.wrap_at_commit(reason, state.conn, state.diagnostics_budget_ms)
  end

  defp wrap_commit_error(reason, _state), do: XqliteEcto3.Error.wrap(reason)

  @impl DBConnection
  def handle_rollback(opts, state) do
    mode = Keyword.get(opts, :mode, :transaction)
    start_md = %{conn: state.conn, mode: mode}

    span_with_stop_metadata [:xqlite_ecto3, :handle_rollback], start_md do
      result =
        case mode do
          :savepoint ->
            case savepoint_to_close(state) do
              {:ok, name} -> rollback_savepoint(name, state)
              {:error, error} -> {:disconnect, error, state}
            end

          _mode ->
            rollback_or_status(state)
        end

      classify_dbc(result, start_md)
    end
  end

  defp rollback_savepoint(name, state) do
    with :ok <- NIF.rollback_to_savepoint(state.conn, name),
         :ok <- Xqlite.retry_busy(state.conn, fn -> NIF.release_savepoint(state.conn, name) end) do
      {:ok, nil, released_savepoint_state(state)}
    else
      {:error, reason} -> {:disconnect, wrap_transaction_error(reason), state}
    end
  end

  # A savepoint-mode close names the savepoint its matching begin
  # opened, counting from a number the driver keeps — and raw
  # transaction control in the caller's own SQL ends savepoints without
  # touching that number. So the connection is asked first, with the
  # same side-effect-free read handle_rollback/2 answers the status
  # from. Both refusals disconnect: what the counter describes is gone,
  # so nothing further can run on that connection.
  defp savepoint_to_close(state) do
    case NIF.transaction_status(state.conn) do
      {:ok, false} -> {:error, savepoint_without_transaction_error(state)}
      _open_or_unreadable -> named_savepoint(state)
    end
  end

  defp named_savepoint(%__MODULE__{savepoint: n} = state) when n > 0 do
    {:ok, savepoint_name(state, n - 1)}
  end

  defp named_savepoint(%__MODULE__{savepoint: n}) do
    {:error, savepoint_counter_underflow_error(n)}
  end

  # handle_begin/2's refusal of the same type tells the caller to open a
  # transaction first, which is not the remedy on the closing side.
  defp savepoint_without_transaction_error(%__MODULE__{savepoint: n}) do
    %XqliteEcto3.Error{
      type: :savepoint_without_transaction,
      message:
        "mode: :savepoint close with no transaction open on this connection — the " <>
          "savepoint it would close ended with the transaction that held it. Under " <>
          "Ecto.Adapters.SQL.Sandbox this state means raw SQL (COMMIT, END or ROLLBACK) " <>
          "in the test body ended the sandbox's transaction.",
      details: %{mode: :savepoint, transaction_status: :idle, savepoint: n}
    }
  end

  defp savepoint_counter_underflow_error(n) do
    %XqliteEcto3.Error{
      type: :savepoint_counter_underflow,
      message:
        "mode: :savepoint close with no managed savepoint open — the driver has #{n} of " <>
          "them, so this close would name a savepoint that was never opened. Raw " <>
          "transaction control in the caller's own SQL ends the savepoints the driver " <>
          "counts without telling it.",
      details: %{mode: :savepoint, savepoint: n}
    }
  end

  # DBConnection's contract for a rollback the transaction status
  # forbids: answer the status, run nothing. Raw COMMIT, END or ROLLBACK
  # in the caller's own SQL ends the transaction underneath the driver,
  # and this is what makes Ecto's sandbox and DBConnection name that
  # cause instead of a statement SQLite refused. The status read has to
  # be live and free of side effects, which is what the contract allows:
  # a BEGIN that bypassed handle_execute/4 leaves the cached flag stale.
  defp rollback_or_status(state) do
    case NIF.transaction_status(state.conn) do
      {:ok, false} -> {:idle, %{state | transaction_status: :idle, savepoint: 0}}
      _open_or_unreadable -> rolled_back(state)
    end
  end

  defp rolled_back(state) do
    case NIF.rollback(state.conn) do
      :ok ->
        {:ok, nil, %{state | transaction_status: :idle, savepoint: 0}}

      {:error, reason} ->
        {:disconnect, wrap_transaction_error(reason), state}
    end
  end

  # Prefix keeps our managed savepoint stack distinct from any raw
  # SAVEPOINT a user might run themselves, so a stray user savepoint
  # cannot collide with xqlite_sp_0, xqlite_sp_1, ...
  defp savepoint_name(%__MODULE__{savepoint_prefix: prefix}, n) when is_integer(n) do
    "xqlite_sp_#{prefix}_#{n}"
  end

  @impl DBConnection
  def handle_prepare(%XqliteEcto3.Query{} = query, _opts, state) do
    {:ok, %{query | ref: make_ref()}, state}
  end

  # Meta-operation, not a statement: hands `XqliteEcto3.with_xqlite/3` the
  # raw NIF connection. Deliberately outside the handle_execute telemetry
  # span — nothing runs against the database here. The status read is why
  # `with_xqlite/3` asks a second time on the way out of its callback:
  # transaction control the callback ran on that raw connection reached
  # SQLite without passing the statement path that keeps the flag true.
  @impl DBConnection
  def handle_execute(%XqliteEcto3.RawConn{} = query, _params, _opts, state) do
    {:ok, query, state.conn, refresh_transaction_status(state)}
  end

  def handle_execute(query, params, opts, state) do
    timeout = Keyword.get(opts, :timeout, 15_000)
    sql = IO.iodata_to_binary(query.statement)
    start_md = %{conn: state.conn, query: query, sql: sql}
    started_at_ms = System.monotonic_time(:millisecond)

    span_with_stop_metadata [:xqlite_ecto3, :handle_execute], start_md do
      result =
        case run_statement(state, sql, params, timeout) do
          {:ok, %{columns: [], changes: changes} = result} ->
            {:ok, query, %{result | num_rows: changes, rows: nil},
             sync_after_transaction_control(state, sql)}

          {:ok, result} ->
            {:ok, query, result, state}

          {:error, :operation_cancelled} ->
            disconnect_if_rolled_back(
              %DBConnection.ConnectionError{message: "query timed out"},
              state
            )

          {:error, :connection_closed} ->
            {:disconnect, closed_connection_error(), state}

          {:error, reason} ->
            run_ms = System.monotonic_time(:millisecond) - started_at_ms
            execute_error(reason, sql, params, state, run_ms, remaining_ms(timeout, run_ms))
        end

      classify_dbc(result, start_md)
    end
  end

  # What is left of the statement's own timeout now that it has failed.
  # The two diagnoses below read the database back on this connection
  # and bill that work to the same caller, so they need to know.
  defp remaining_ms(:infinity, _run_ms), do: :infinity
  defp remaining_ms(timeout, run_ms) when is_integer(timeout), do: timeout - run_ms

  # A statement error can take the whole transaction with it: a constraint
  # declared ON CONFLICT ROLLBACK or an OR ROLLBACK statement makes SQLite
  # roll back and return to autocommit while the driver still believes a
  # transaction is open. Letting the body continue would run its statements
  # in autocommit — durably committing writes inside a transaction that
  # will report failure. Disconnect at the point of damage instead, so
  # DBConnection tears the transaction down and no later statement can
  # run. One cheap status read, on the error path only, only while a
  # transaction is supposed to be open — a cancelled write may leave the
  # transaction rolled back and a cancelled read leaves it open. A failed
  # status read means the connection itself is unusable — disconnect, the
  # same disposition checkout/1 and ping/1 give that error.
  defp disconnect_if_rolled_back(wrapped, state) do
    case transaction_verdict(state) do
      :keep -> {:error, wrapped, state}
      :rolled_back -> {:disconnect, wrapped, state}
      :unusable -> {:disconnect, wrapped, state}
    end
  end

  defp transaction_verdict(%__MODULE__{transaction_status: :transaction} = state) do
    case NIF.transaction_status(state.conn) do
      {:ok, true} -> :keep
      {:ok, false} -> :rolled_back
      {:error, _read_failed} -> :unusable
    end
  end

  defp transaction_verdict(_state), do: :keep

  # The wrapping below reads the database back through this same
  # connection for the index names and the FK replay, so the verdict is
  # taken before any of those reads. A connection that rolled its
  # transaction back still reads, so it keeps the enrichment on its way
  # out; one whose own status could not be read cannot be read at all,
  # and its error carries what SQLite gave, unenriched.
  #
  # A transaction still open when the diagnosis starts can be gone by
  # the time it ends: the FK replay runs the caller's own statement
  # again as a write, and a write SQLite answers by rolling back takes
  # the transaction with it. So the verdict is taken again afterwards.
  defp execute_error(reason, sql, params, state, run_ms, remaining_ms) do
    case transaction_verdict(state) do
      :keep ->
        reason
        |> wrap_execute_error(sql, params, state, run_ms, remaining_ms)
        |> disconnect_if_rolled_back(state)

      :rolled_back ->
        {:disconnect, wrap_execute_error(reason, sql, params, state, run_ms, remaining_ms), state}

      :unusable ->
        wrapped =
          reason
          |> XqliteEcto3.Error.wrap()
          |> put_statement(sql)

        {:disconnect, wrapped, state}
    end
  end

  # DBConnection's own error for a connection that is gone, and what
  # every closed-connection report inside a checked-out operation wears:
  # whoever closed it, nothing more can run on it, so it leaves the pool
  # instead of coming back as an ordinary statement error.
  defp closed_connection_error do
    %DBConnection.ConnectionError{message: "connection closed during the operation"}
  end

  defp wrap_transaction_error(:connection_closed), do: closed_connection_error()
  defp wrap_transaction_error(reason), do: XqliteEcto3.Error.wrap(reason)

  # BEGIN/COMMIT/ROLLBACK/SAVEPOINT/RELEASE run as ordinary SQL (Repo.query,
  # Ecto.Adapters.SQL.query) never reach handle_begin & friends, so without
  # this the cached flag the guard above reads would stay stale for the whole
  # life of the connection: checkout/1 syncs it once, right after connect, and
  # DBConnection never calls it again. Re-read SQLite's real state after any
  # columnless statement whose leading keyword is transaction control. A
  # statement that returns columns never gets here at all, and for the ones
  # that do, a statement not starting with one of these keywords' letters
  # costs a single leading-byte test; the status read runs only on the
  # handful of statements whose whole keyword matches.
  @transaction_control ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"]
  @transaction_control_initials [?B, ?C, ?E, ?R, ?S, ?b, ?c, ?e, ?r, ?s]
  @longest_transaction_control 9

  defp sync_after_transaction_control(state, sql) do
    case leading_keyword(sql) do
      keyword when keyword in @transaction_control -> refresh_transaction_status(state)
      _other -> state
    end
  end

  # With top-level savepoints refused at handle_begin, the enclosing
  # transaction is still open when the outermost managed savepoint releases;
  # the status read is a cheap belt against drift a raw caller bypassing the
  # driver can cause. Nested releases stay read-free.
  defp released_savepoint_state(state) do
    state = %{state | savepoint: state.savepoint - 1}

    case state.savepoint do
      sp when sp <= 0 -> refresh_transaction_status(state)
      _nested -> state
    end
  end

  defp refresh_transaction_status(state) do
    case NIF.transaction_status(state.conn) do
      {:ok, true} -> %{state | transaction_status: :transaction}
      # autocommit means every savepoint is gone too — the managed counter
      # must follow the flag or the next outermost release is misread as
      # nested and skips its status read (the guard then over-disconnects)
      {:ok, false} -> %{state | transaction_status: :idle, savepoint: 0}
      {:error, _reason} -> state
    end
  end

  # SQLite skips comments before the first token: a line comment runs to the
  # next newline, a block comment to the first `*/` (never nested), and either
  # kind may instead run to end of input — in which case no statement executes,
  # so falling through to nil (no sync) is correct.
  defp leading_keyword(<<"--", rest::binary>>) do
    case :binary.match(rest, "\n") do
      {i, 1} -> leading_keyword(binary_part(rest, i + 1, byte_size(rest) - i - 1))
      :nomatch -> nil
    end
  end

  defp leading_keyword(<<"/*", rest::binary>>) do
    case :binary.match(rest, "*/") do
      {i, 2} -> leading_keyword(binary_part(rest, i + 2, byte_size(rest) - i - 2))
      :nomatch -> nil
    end
  end

  # A leading semicolon is an empty statement SQLite steps over, and a UTF-8
  # BOM (what Windows editors put at the start of a .sql file) is skipped by
  # SQLite's tokenizer — both must not hide the transaction keyword behind
  # them from this sync.
  defp leading_keyword(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v, ?;] do
    leading_keyword(rest)
  end

  defp leading_keyword(<<0xEF, 0xBB, 0xBF, rest::binary>>) do
    leading_keyword(rest)
  end

  defp leading_keyword(<<c, _rest::binary>> = sql) when c in @transaction_control_initials do
    length = keyword_length(sql, 0)

    sql
    |> binary_part(0, length)
    |> String.upcase()
  end

  defp leading_keyword(_sql), do: nil

  defp keyword_length(<<c, rest::binary>>, length)
       when length < @longest_transaction_control and (c in ?A..?Z or c in ?a..?z) do
    keyword_length(rest, length + 1)
  end

  defp keyword_length(_rest, length), do: length

  # Statement cache: prepared statements live per connection, keyed by SQL
  # text, LRU-evicted beyond :statement_cache_size (0 disables). SQL that
  # stmt_prepare refuses — several statements in one call, whitespace only —
  # is refused with the same structured reason the uncached path gives it,
  # and nothing is cached.
  defp run_statement(%{stmt_cache_size: 0} = state, sql, params, timeout) do
    execute_with_cancel(state, sql, params, timeout)
  end

  defp run_statement(state, sql, params, timeout) do
    case cache_table_answer(state, :info, [:size]) do
      :table_gone ->
        execute_with_cancel(state, sql, params, timeout)

      {:ok, cached_count} ->
        with {:ok, stmt} <- checkout_stmt(state, sql, cached_count) do
          run_cached_stmt(state, stmt, params, timeout)
        end
    end
  end

  # ETS raises ArgumentError for a table that disconnect/2 deleted or that ended with its
  # owner, and :ets.info/2 answers :undefined; no caller passes anything else ETS refuses.
  defp cache_table_answer(state, function, args) do
    answer = apply(:ets, function, [state.stmt_cache | args])
    if answer == :undefined, do: :table_gone, else: {:ok, answer}
  rescue
    ArgumentError -> :table_gone
  end

  defp checkout_stmt(state, sql, cached_count) do
    case cache_table_answer(state, :lookup, [sql]) do
      :table_gone ->
        prepare_and_cache(state, sql)

      {:ok, [{^sql, stmt, _last_use}]} ->
        emit(
          [:xqlite_ecto3, :statement_cache, :hit],
          %{monotonic_time: System.monotonic_time(:nanosecond), cached_count: cached_count},
          %{conn: state.conn, sql: sql}
        )

        touch_stmt(state, sql)
        {:ok, stmt}

      {:ok, []} ->
        emit(
          [:xqlite_ecto3, :statement_cache, :miss],
          %{monotonic_time: System.monotonic_time(:nanosecond), cached_count: cached_count},
          %{conn: state.conn, sql: sql}
        )

        prepare_and_cache(state, sql)
    end
  end

  defp prepare_and_cache(state, sql) do
    prepare = fn -> NIF.stmt_prepare(state.conn, sql) end

    with {:ok, stmt} <- Xqlite.retry_busy(state.conn, prepare) do
      insert_stmt(state, sql, stmt)
      {:ok, stmt}
    end
  end

  defp touch_stmt(state, sql) do
    cache_table_answer(state, :update_element, [sql, {3, System.unique_integer([:monotonic])}])
  end

  defp insert_stmt(state, sql, stmt) do
    cache_table_answer(state, :insert, [{sql, stmt, System.unique_integer([:monotonic])}])
    evict_over_capacity(state)
  end

  defp evict_over_capacity(state) do
    with {:ok, cached_count} when cached_count > state.stmt_cache_size <-
           cache_table_answer(state, :info, [:size]),
         {:ok, rows} <- cache_table_answer(state, :tab2list, []) do
      [{sql, stmt, _last_use} | _] = List.keysort(rows, 2)
      cache_table_answer(state, :delete, [sql])
      _ = NIF.stmt_finalize(stmt)

      emit(
        [:xqlite_ecto3, :statement_cache, :evicted],
        %{monotonic_time: System.monotonic_time(:nanosecond), cached_count: cached_count},
        %{conn: state.conn, sql: sql}
      )
    end
  end

  defp run_cached_stmt(%{conn: conn} = state, stmt, params, timeout) do
    result =
      with :ok <- NIF.stmt_bind(stmt, params),
           {:ok, total_before} <- NIF.total_changes(conn) do
        with_cancel_tokens(state, timeout, fn tokens ->
          collect_rows(conn, stmt, total_before, tokens, [])
        end)
      end

    pristine_stmt(state, stmt)
    result
  end

  defp collect_rows(conn, stmt, total_before, tokens, acc) do
    step = fn -> NIF.stmt_multi_step_cancellable(stmt, @stmt_batch_size, tokens) end

    case Xqlite.retry_busy(stmt, step, cancel_tokens: tokens) do
      {:ok, %{rows: rows, done: false}} ->
        collect_rows(conn, stmt, total_before, tokens, [rows | acc])

      {:ok, %{rows: rows, done: true}} ->
        finish_cached_stmt(conn, stmt, total_before, Enum.reverse([rows | acc]))

      {:error, _} = err ->
        err
    end
  end

  defp finish_cached_stmt(conn, stmt, total_before, row_batches) do
    names = NIF.stmt_column_names(stmt)
    changes = changes_since(conn, total_before)

    with {:ok, columns} <- names, {:ok, changes} <- changes do
      rows = Enum.concat(row_batches)
      {:ok, %{columns: columns, rows: rows, num_rows: length(rows), changes: changes}}
    end
  end

  # sqlite3_changes() is sticky — it keeps the last DML's count across
  # intervening SELECT/DDL/PRAGMA statements. An empty-columns heuristic for
  # "did this change rows" is wrong twice: RETURNING DML has columns yet
  # changed rows, and DDL/PRAGMA has none yet must report 0, not the stale
  # count. Gate on sqlite3_total_changes() moving instead, mirroring
  # query_with_changes. Reading these counters here is safe because
  # DBConnection holds this connection exclusively for the whole
  # handle_execute call — nothing can interleave another write.
  defp changes_since(conn, total_before) do
    case NIF.total_changes(conn) do
      {:ok, ^total_before} -> {:ok, 0}
      {:ok, _moved} -> NIF.changes(conn)
      {:error, _} = err -> err
    end
  end

  # Back to a reusable state: reset the program, drop the bindings. Runs on
  # both completion and error paths so a cached statement never carries
  # stale execution state into its next use.
  defp pristine_stmt(state, stmt) do
    case NIF.stmt_reset(stmt) do
      :ok ->
        NIF.stmt_clear_bindings(stmt)

      {:error, _} ->
        cache_table_answer(state, :match_delete, [{:_, stmt, :_}])
        NIF.stmt_finalize(stmt)
    end
  end

  # A UNIQUE violation names only the table and columns, so the real
  # index name is read back from the database here — bounded read-only
  # pragma lookups on a path that has already failed, always on.
  defp wrap_execute_error(
         reason,
         sql,
         params,
         %__MODULE__{rich_fk_diagnostics: true} = state,
         run_ms,
         remaining_ms
       ) do
    reason
    |> diagnose_fk(sql, params, state, run_ms, remaining_ms)
    |> XqliteEcto3.UniqueIndexNames.resolve(
      state.conn,
      state.diagnostics_budget_ms,
      remaining_ms
    )
    |> put_statement(sql)
  end

  defp wrap_execute_error(reason, sql, _params, state, _run_ms, remaining_ms) do
    reason
    |> XqliteEcto3.Error.wrap()
    |> XqliteEcto3.UniqueIndexNames.resolve(
      state.conn,
      state.diagnostics_budget_ms,
      remaining_ms
    )
    |> put_statement(sql)
  end

  # A raw COMMIT, END, or RELEASE that fails on a deferred violation leaves
  # the transaction open with the violating rows still present: diagnose
  # in place; replaying transaction control would only reset its pragmas.
  defp diagnose_fk(reason, sql, params, state, run_ms, remaining_ms) do
    if leading_keyword(sql) in ["COMMIT", "END", "RELEASE"] do
      XqliteEcto3.FkDiagnostics.wrap_at_commit(
        reason,
        state.conn,
        state.diagnostics_budget_ms,
        remaining_ms
      )
    else
      XqliteEcto3.FkDiagnostics.wrap_with_replay(
        reason,
        state.conn,
        sql,
        params,
        state.diagnostics_budget_ms,
        remaining_ms,
        first_run_ms: run_ms
      )
    end
  end

  defp put_statement(%XqliteEcto3.Error{} = err, sql), do: %{err | statement: sql}

  @impl DBConnection
  def handle_close(_query, _opts, state) do
    {:ok, nil, state}
  end

  @impl DBConnection
  def handle_declare(query, params, opts, state) do
    sql = IO.iodata_to_binary(query.statement)
    start_md = %{conn: state.conn, query: query, sql: sql}

    span_with_stop_metadata [:xqlite_ecto3, :handle_declare], start_md do
      # No unique-index name lookup on this path. Streamed DML (an
      # INSERT ... RETURNING through Ecto.Adapters.SQL.stream/4) CAN
      # violate UNIQUE here; its error stays correctly classified but
      # reports unique_index_lookup: :not_run — no changeset traverses
      # a stream, so the resolved names have no consumer on this path.
      result =
        case Xqlite.retry_busy(state.conn, fn -> NIF.stream_open(state.conn, sql, params) end) do
          {:ok, handle} ->
            case NIF.stream_get_columns(handle) do
              {:ok, columns} ->
                batch_size = batch_size_from_opts(opts)

                {:ok, query, %{handle: handle, columns: columns, batch_size: batch_size}, state}

              {:error, reason} ->
                NIF.stream_close(handle)
                stream_error(reason, sql, state)
            end

          {:error, reason} ->
            stream_error(reason, sql, state)
        end

      classify_dbc(result, start_md)
    end
  end

  @impl DBConnection
  def handle_fetch(query, cursor, opts, state) do
    timeout = Keyword.get(opts, :timeout, 15_000)
    start_md = %{conn: state.conn, cursor: cursor}

    span_with_stop_metadata [:xqlite_ecto3, :handle_fetch], start_md do
      result =
        case fetch_with_cancel(state, cursor, timeout) do
          {:ok, %{rows: rows}} ->
            r = %{
              columns: cursor.columns,
              rows: rows,
              num_rows: length(rows)
            }

            {:cont, r, sync_after_streamed_control(query, cursor, state)}

          :done ->
            {:halt, %{columns: cursor.columns, rows: [], num_rows: 0},
             sync_after_streamed_control(query, cursor, state)}

          {:error, :operation_cancelled} ->
            disconnect_if_rolled_back(
              %DBConnection.ConnectionError{message: "query timed out"},
              state
            )

          {:error, reason} ->
            sql = IO.iodata_to_binary(query.statement)
            stream_error(reason, sql, state)
        end

      classify_dbc(result, start_md)
    end
  end

  # A deadline's token is spent once, so a batch cannot share one with the
  # batch before it. A cancel inside the fetch closes the stream; the handle
  # it leaves answers `:done` on a further fetch and `:ok` on close, so
  # `handle_deallocate/4` still runs unchanged.
  defp fetch_with_cancel(state, %{handle: handle, batch_size: batch_size}, timeout) do
    with_cancel_tokens(state, timeout, fn tokens ->
      fetch = fn -> NIF.stream_fetch_cancellable(handle, batch_size, tokens) end
      Xqlite.retry_busy(handle, fetch, cancel_tokens: tokens)
    end)
  end

  # A declared cursor steps its statement on the first fetch, not at declare.
  defp sync_after_streamed_control(_query, %{columns: [_ | _]}, state), do: state

  defp sync_after_streamed_control(query, _cursor, state) do
    sql = IO.iodata_to_binary(query.statement)
    sync_after_transaction_control(state, sql)
  end

  defp stream_error(:connection_closed, _sql, state) do
    {:disconnect, closed_connection_error(), state}
  end

  defp stream_error(reason, sql, state) do
    reason
    |> XqliteEcto3.Error.wrap()
    |> put_statement(sql)
    |> disconnect_if_rolled_back(state)
  end

  @impl DBConnection
  def handle_deallocate(_query, cursor, _opts, state) do
    start_md = %{conn: state.conn, cursor: cursor}

    span_with_stop_metadata [:xqlite_ecto3, :handle_deallocate], start_md do
      _ = NIF.stream_close(cursor.handle)
      result = {:ok, nil, state}
      classify_dbc(result, start_md)
    end
  end

  # Whatever the caller asked for goes to the library as written: it
  # refuses anything that is not a batch size by name, and a size nobody
  # asked for is worse than an error — `:max_rows` is there to bound the
  # memory one batch holds.
  defp batch_size_from_opts(opts) do
    Keyword.get(opts, :max_rows, @default_stream_batch_size)
  end

  defp execute_with_cancel(%{conn: conn} = state, sql, params, timeout) do
    with_cancel_tokens(state, timeout, fn tokens ->
      execute = fn -> NIF.query_with_changes_cancellable(conn, sql, params, tokens) end
      Xqlite.retry_busy(conn, execute, cancel_tokens: tokens)
    end)
  end

  defp with_cancel_tokens(state, :infinity, call), do: call.([state.cancel_token])

  defp with_cancel_tokens(state, timeout, call) when is_integer(timeout) do
    {:ok, token} = NIF.create_cancel_token()
    canceller = Cancellation.spawn_canceller(token, timeout)

    try do
      call.([token, state.cancel_token])
    after
      send(canceller, :stop)
    end
  end

  defp classify({:ok, _state} = result, start_md) do
    {result, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}
  end

  defp classify({:error, reason} = result, start_md) do
    {result, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
  end

  defp classify_dbc(result, start_md) do
    case result do
      {:ok, _, _} ->
        {result, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:ok, _, _, _} ->
        {result, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:cont, _, _} ->
        {result, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:halt, _, _} ->
        {result, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:error, error, _state} ->
        {result, Map.merge(start_md, %{result_class: :error, error_reason: error})}

      {:disconnect, error, _state} ->
        {result, Map.merge(start_md, %{result_class: :error, error_reason: {:disconnect, error}})}

      {status, _state} when status in [:idle, :transaction] ->
        {result,
         Map.merge(start_md, %{result_class: :error, error_reason: {:transaction_status, status}})}

      # A callback answer none of the above anticipates is still an
      # answer: report it as one instead of raising inside the span,
      # which would turn a wrong return value into an exception event.
      other ->
        {other,
         Map.merge(start_md, %{result_class: :error, error_reason: {:unclassified, other}})}
    end
  end
end
