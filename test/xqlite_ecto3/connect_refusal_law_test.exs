defmodule XqliteEcto3.ConnectRefusalLawTest do
  @moduledoc """
  The rule every connect-time refusal has to obey: it names the repo
  configuration key it refused and the value it was given.

  A connect error that says only `wal` leaves the reader guessing which
  setting was wrong and what about it was wrong. So each validator refuses
  with the key and the value together, and `XqliteEcto3.Error.wrap/1` turns
  that into `details: %{key: key, value: value}` under the tag that says
  which check refused.

  The domain is hostile on purpose: every key meets integers, floats,
  strings — including the string spelling of a value that would be valid as
  an atom — booleans and atoms from a neighbouring setting, filtered down to
  the values that key really refuses.

  Two options reach the library as given and name no key when it refuses
  them: a `database` binary, and `custom_pragmas`. A `database` that is not
  a binary never gets that far: it is refused with its key like any other
  option. A custom pragma that fails comes back under the library's own
  reason: a value no statement can carry — a bitstring that is no whole
  number of bytes, bytes that are no UTF-8, text holding a NUL byte — under
  the reason for its kind, and a name no PRAGMA can have under
  `:invalid_pragma_name`, the name's bytes in `details`.

  Whatever fails once the database is open, the connect closes it before
  it answers.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias XqliteEcto3.Driver

  @law_runs 2000

  @journal_modes [:delete, :truncate, :persist, :memory, :wal, :off]
  @synchronous_levels [:off, :normal, :full, :extra]
  @temp_stores [:default, :file, :memory]
  @auto_vacuum_modes [:none, :full, :incremental]
  @transaction_modes [:deferred, :immediate, :exclusive]
  @hook_kinds [:update, :wal, :commit, :rollback, :progress]
  @int32_max 2_147_483_647

  # Atoms that read like a setting but belong to another one, or to nothing.
  @stray_atoms [:nope, :Wal, :WAL, :yes, :no, :infinity, :on, :off, :none, :full, :memory]

  # Floats as a fixed set: StreamData's float/0 costs time quadratic in the
  # size parameter, and three awkward values cover the same ground here.
  @stray_floats [1.5, -0.5, 2.5e9]

  @non_name_bytes Enum.reject(0..255, &(&1 in ?a..?z or &1 in ?A..?Z or &1 in ?0..?9 or &1 == ?_))

  describe "every rejected configuration value carries its key and value" do
    property "over generated values no validator accepts" do
      check all({key, tag, value} <- rejected_option(), max_runs: @law_runs) do
        assert {:error, %XqliteEcto3.Error{type: ^tag, details: details}} =
                 [database: ":memory:"] |> Keyword.put(key, value) |> Driver.connect()

        assert details == %{key: key, value: value}
      end
    end

    property "a hooks list whose tail is not a list names the whole list" do
      check all(
              entries <- StreamData.list_of(hook_entry(), min_length: 1, max_length: 3),
              tail <- StreamData.member_of(@stray_atoms),
              max_runs: @law_runs
            ) do
        hooks = entries ++ tail

        assert {:error, %XqliteEcto3.Error{type: :invalid_hooks_config, details: details}} =
                 Driver.connect(database: ":memory:", hooks: hooks)

        assert details == %{key: :hooks, value: hooks}
      end
    end

    test "a hooks list ending in an atom names the whole list even when its listener is alive" do
      Process.register(self(), :xq_connect_law_improper)
      hooks = [{:update, :xq_connect_law_improper} | :tail]

      assert {:error, %XqliteEcto3.Error{type: :invalid_hooks_config, details: details}} =
               Driver.connect(database: ":memory:", hooks: hooks)

      assert details == %{key: :hooks, value: hooks}
    end

    test "a database that is not a binary names the database key" do
      for value <- [nil, :memory] do
        assert {:error, %XqliteEcto3.Error{type: :invalid_database, details: details}} =
                 Driver.connect(database: value)

        assert details == %{key: :database, value: value}
      end
    end

    test "a journal mode spelled as a string names the key, not just the value" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_journal_mode, details: details}} =
               Driver.connect(database: ":memory:", journal_mode: "wal")

      assert details == %{key: :journal_mode, value: "wal"}
    end

    test "a transaction mode in the connection-mode key keeps its own tag" do
      assert {:error,
              %XqliteEcto3.Error{type: :transaction_mode_as_connection_mode, details: details}} =
               Driver.connect(database: ":memory:", mode: :immediate)

      assert details == %{key: :mode, value: :immediate}
    end

    property "a custom pragma that is not a name and a value names the entry" do
      check all(entry <- rejected_custom_pragma(), max_runs: @law_runs) do
        assert {:error, %XqliteEcto3.Error{type: :invalid_custom_pragma, details: details}} =
                 Driver.connect(database: ":memory:", custom_pragmas: [entry])

        assert details == %{key: :custom_pragmas, value: entry}
      end
    end

    test "a custom pragma list that is not a list names the whole option" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_custom_pragmas, details: details}} =
               Driver.connect(database: ":memory:", custom_pragmas: %{journal_size_limit: 1})

      assert details == %{key: :custom_pragmas, value: %{journal_size_limit: 1}}
    end
  end

  describe "a custom pragma value no statement can carry" do
    property "fails the connect under the library's reason for its kind" do
      check all({value, type} <- uncarried_pragma_value(), max_runs: @law_runs) do
        assert {:error, %XqliteEcto3.Error{type: ^type}} =
                 Driver.connect(database: ":memory:", custom_pragmas: [{:user_version, value}])
      end
    end

    test "a NUL byte fails the connect instead of cutting the value short" do
      assert {:error, %XqliteEcto3.Error{type: :null_byte_in_string}} =
               Driver.connect(database: ":memory:", custom_pragmas: [{:journal_mode, "wal\0x"}])
    end
  end

  describe "a custom pragma name no PRAGMA can have" do
    property "comes back as its bytes, under a message that is text" do
      check all(name <- invalid_pragma_name(), max_runs: @law_runs) do
        assert {:error, %XqliteEcto3.Error{type: :invalid_pragma_name} = error} =
                 Driver.connect(database: ":memory:", custom_pragmas: [{name, 1}])

        assert error.details == %{token: to_string(name)}
        assert String.valid?(error.message) and error.message != ""
      end
    end

    test "a name that is no UTF-8 keeps its bytes out of the message" do
      assert {:error, %XqliteEcto3.Error{details: details} = error} =
               Driver.connect(database: ":memory:", custom_pragmas: [{<<0xFF>>, 1}])

      assert details == %{token: <<0xFF>>}
      assert String.valid?(error.message)
    end
  end

  describe "a connect that fails once the database is open" do
    @tag :tmp_dir
    property "closes the database before it answers", %{tmp_dir: dir} do
      path = seeded_file!(dir)

      check all(opts <- failing_after_open(), max_runs: @law_runs) do
        assert {:error, %XqliteEcto3.Error{}} = Driver.connect([database: path] ++ opts)
        refute File.exists?(path <> "-wal")
      end
    end

    @tag :tmp_dir
    test "a subscriber nobody registered leaves no connection open", %{tmp_dir: dir} do
      path = seeded_file!(dir)

      assert {:error, %XqliteEcto3.Error{type: :hook_subscriber_not_registered}} =
               Driver.connect(database: path, hooks: [update: :xq_connect_law_absentee])

      refute File.exists?(path <> "-wal")
    end
  end

  describe "hook refusals carry the option or the entry that was refused" do
    property "a refused option of any kind names that option and its value" do
      check all(
              kind <- StreamData.member_of(@hook_kinds),
              {key, value} <- rejected_hook_option(),
              max_runs: @law_runs
            ) do
        assert {:error, %XqliteEcto3.Error{type: :invalid_hook_option, details: details}} =
                 Driver.connect(
                   database: ":memory:",
                   hooks: [{kind, {:xq_connect_law_listener, [{key, value}]}}]
                 )

        assert details == %{key: key, value: value}
      end
    end

    test "an option of another kind and an option given twice name the option" do
      for {opts, details} <- [
            {[every_n: 5], %{key: :every_n, value: 5}},
            {[tag: :a, tag: :b], %{key: :tag, value: :a}}
          ] do
        assert {:error, %XqliteEcto3.Error{type: :invalid_hook_option, details: ^details}} =
                 Driver.connect(
                   database: ":memory:",
                   hooks: [update: {:xq_connect_law_listener, opts}]
                 )
      end
    end

    test "a hooks value that is not a list names the hooks key" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_hooks_config, details: details}} =
               Driver.connect(database: ":memory:", hooks: :update)

      assert details == %{key: :hooks, value: :update}
    end

    test "an unknown hook kind names the hooks key and the entry" do
      assert {:error, %XqliteEcto3.Error{type: :invalid_hook_config, details: details}} =
               Driver.connect(database: ":memory:", hooks: [frobnicate: :some_listener])

      assert details == %{key: :hooks, value: {:frobnicate, :some_listener}}
    end

    test "options that are not a keyword list name the hooks key" do
      for kind <- @hook_kinds do
        assert {:error, %XqliteEcto3.Error{type: :invalid_hook_config, details: details}} =
                 Driver.connect(
                   database: ":memory:",
                   hooks: [{kind, {:xq_connect_law_listener, [1, 2, 3]}}]
                 )

        assert details == %{key: :hooks, value: {kind, [1, 2, 3]}}
      end
    end

    test "a subscriber name nobody registered names the hooks key and the name" do
      assert {:error, %XqliteEcto3.Error{type: :hook_subscriber_not_registered, details: details}} =
               Driver.connect(database: ":memory:", hooks: [update: :xq_connect_law_absentee])

      assert details == %{key: :hooks, value: :xq_connect_law_absentee}
    end

    test "a name registered to a port is no subscriber" do
      {:ok, socket} = :gen_udp.open(0)
      Process.register(socket, :xq_connect_law_port)

      assert {:error, %XqliteEcto3.Error{type: :hook_subscriber_not_registered, details: details}} =
               Driver.connect(database: ":memory:", hooks: [update: :xq_connect_law_port])

      assert details == %{key: :hooks, value: :xq_connect_law_port}
    end
  end

  # Each entry is a key, the tag its refusal carries, and the test for a
  # value that key accepts — everything else is a refusal this law covers.
  defp validated_options do
    [
      {:database, :invalid_database, &is_binary/1, []},
      {:mode, :invalid_connection_mode,
       &(&1 in [:readwrite, :readonly] or &1 in [:transaction, :savepoint | @transaction_modes]),
       [:readwrite, :readonly]},
      {:default_transaction_mode, :invalid_default_transaction_mode, &(&1 in @transaction_modes),
       @transaction_modes},
      {:statement_cache_size, :invalid_statement_cache_size, &(is_integer(&1) and &1 >= 0), []},
      {:busy_timeout, :invalid_busy_timeout, &(&1 == :infinity or &1 in 0..@int32_max),
       [:infinity]},
      {:journal_mode, :invalid_journal_mode, &(&1 in @journal_modes), @journal_modes},
      {:synchronous, :invalid_synchronous, &(&1 in @synchronous_levels), @synchronous_levels},
      {:temp_store, :invalid_temp_store, &(&1 in @temp_stores), @temp_stores},
      {:foreign_keys, :invalid_foreign_keys, &is_boolean/1, [true, false]},
      {:trusted_schema, :invalid_trusted_schema, &is_boolean/1, [true, false]},
      {:cache_size, :invalid_cache_size, &(&1 in -2_147_483_648..@int32_max), []},
      {:auto_vacuum, :invalid_auto_vacuum, &(is_nil(&1) or &1 in @auto_vacuum_modes),
       @auto_vacuum_modes},
      {:wal_autocheckpoint, :invalid_wal_autocheckpoint, &(is_nil(&1) or &1 in 0..@int32_max),
       []},
      {:mmap_size, :invalid_mmap_size, &(is_nil(&1) or &1 in 0..68_719_476_736), []},
      {:rich_fk_diagnostics, :invalid_rich_fk_diagnostics, &is_boolean/1, [true, false]},
      {:diagnostics_budget_ms, :invalid_diagnostics_budget_ms, &(is_integer(&1) and &1 >= 0), []},
      {:hooks, :invalid_hooks_config, &is_list/1, []},
      {:custom_pragmas, :invalid_custom_pragmas, &is_list/1, []}
    ]
  end

  defp rejected_option do
    gen all(
          {key, tag, accepted?, spellable} <- StreamData.member_of(validated_options()),
          value <- refused_value(accepted?, spellable)
        ) do
      {key, tag, value}
    end
  end

  # The string spellings of the values the key would accept as atoms are in
  # the domain deliberately: that spelling used to be reported as a message
  # with no key beside it.
  defp refused_value(accepted?, spellable) do
    [
      StreamData.integer(),
      StreamData.member_of([2_147_483_648, -2_147_483_649, 68_719_476_737, 2 ** 64]),
      StreamData.member_of(@stray_floats),
      StreamData.string(:ascii, max_length: 8),
      StreamData.member_of(@stray_atoms),
      StreamData.boolean(),
      StreamData.member_of([nil | Enum.map(spellable, &to_string/1)])
    ]
    |> StreamData.one_of()
    |> StreamData.filter(fn value -> not accepted?.(value) end, 100)
  end

  defp hook_entry do
    StreamData.tuple(
      {StreamData.member_of([:update, :wal, :commit, :rollback, :progress, :frobnicate]),
       StreamData.member_of(@stray_atoms)}
    )
  end

  defp rejected_custom_pragma do
    StreamData.one_of([
      StreamData.integer(),
      StreamData.member_of(@stray_floats),
      StreamData.string(:ascii, max_length: 8),
      StreamData.member_of(@stray_atoms),
      StreamData.boolean(),
      StreamData.list_of(StreamData.integer(), max_length: 2),
      StreamData.tuple({StreamData.integer(), StreamData.integer()}),
      StreamData.tuple({StreamData.member_of(@stray_floats), StreamData.integer()}),
      StreamData.tuple(
        {StreamData.atom(:alphanumeric), StreamData.integer(), StreamData.integer()}
      )
    ])
  end

  defp uncarried_pragma_value do
    StreamData.one_of([
      gen all(
            bytes <- StreamData.binary(max_length: 8),
            bits <- StreamData.integer(1..7),
            tail <- StreamData.integer(0..127)
          ) do
        {<<bytes::binary, tail::size(bits)>>, :unsupported_data_type}
      end,
      gen all(
            text <- StreamData.string(:printable, max_length: 8),
            bytes <- StreamData.list_of(StreamData.integer(1..255), max_length: 4)
          ) do
        {text <> <<0xFF>> <> :erlang.list_to_binary(bytes), :invalid_utf8_in_string}
      end,
      gen all(
            left <- StreamData.string(:printable, max_length: 8),
            right <- StreamData.string(:printable, max_length: 8)
          ) do
        {left <> <<0>> <> right, :null_byte_in_string}
      end
    ])
  end

  defp invalid_pragma_name do
    StreamData.one_of([
      StreamData.member_of([nil, ""]),
      gen all(
            head <- StreamData.string(:alphanumeric, max_length: 6),
            byte <- StreamData.member_of(@non_name_bytes),
            tail <- StreamData.binary(max_length: 4)
          ) do
        head <> <<byte>> <> tail
      end
    ])
  end

  defp failing_after_open do
    StreamData.one_of([
      StreamData.map(invalid_pragma_name(), &[custom_pragmas: [{&1, 1}]]),
      StreamData.map(uncarried_pragma_value(), fn {value, _type} ->
        [custom_pragmas: [{:user_version, value}]]
      end),
      StreamData.map(rejected_hook_option(), &[hooks: [progress: {:xq_absent, [&1]}]]),
      StreamData.constant(hooks: [update: :xq_connect_law_absentee])
    ])
  end

  # A table in WAL mode: every open of the file starts its -wal file, and
  # only the close of the last connection on it removes that file.
  defp seeded_file!(dir) do
    path = Path.join(dir, "seeded.db")
    {:ok, state} = Driver.connect(database: path)
    {:ok, _} = XqliteNIF.query(state.conn, "CREATE TABLE t(x)", [])
    :ok = Driver.disconnect(:seeded, state)
    path
  end

  defp rejected_hook_option do
    StreamData.one_of([
      StreamData.map(refused_every_n(), fn value -> {:every_n, value} end),
      StreamData.map(refused_tag(), fn value -> {:tag, value} end),
      unknown_hook_option()
    ])
  end

  defp unknown_hook_option do
    gen all(
          key <- StreamData.member_of([:bogus, :everyn, :Tag, :interval]),
          value <- StreamData.integer()
        ) do
      {key, value}
    end
  end

  defp refused_every_n do
    [
      StreamData.integer(-50..0),
      StreamData.member_of([4_294_967_296, 2 ** 64]),
      StreamData.member_of(@stray_floats),
      StreamData.string(:ascii, max_length: 8),
      StreamData.member_of([nil, :many, true, false])
    ]
    |> StreamData.one_of()
  end

  defp refused_tag do
    [
      StreamData.integer(),
      StreamData.member_of(@stray_floats),
      StreamData.string(:ascii, max_length: 8)
    ]
    |> StreamData.one_of()
  end
end
