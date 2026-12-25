defmodule XqliteEcto3.ErrorWrapTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias XqliteEcto3.Error

  @law_runs 2000

  # xqlite hands these four reasons the object name alone; the sentence
  # around it is the adapter's to rebuild.
  @name_tags [:no_such_table, :no_such_index, :table_exists, :index_exists]

  @struct_tags [:constraint_violation, :sqlite_failure, :sql_input_error]
  @worded_tags [
    :invalid_parameter_count,
    :invalid_batch_size,
    :invalid_blob_bytes,
    :unsupported_atom
  ]

  describe "wrap/1 on {:constraint_violation, map}" do
    test "builds a Constraint payload with subtype, type, and fields" do
      details = %{message: "UNIQUE failed", table: "users", columns: ["email"]}
      e = Error.wrap({:constraint_violation, Map.put(details, :kind, :constraint_unique)})
      assert e.type == :constraint_violation
      assert e.message == "UNIQUE failed"

      assert %Error.Constraint{
               subtype: :constraint_unique,
               message: "UNIQUE failed",
               table: "users",
               columns: ["email"],
               index_name: nil,
               constraint_name: nil
             } = e.details
    end

    test "carries source_type / target_type storage classes" do
      details = %{message: "DATATYPE", source_type: :text, target_type: :integer}
      e = Error.wrap({:constraint_violation, Map.put(details, :kind, :constraint_datatype)})

      assert %Error.Constraint{
               subtype: :constraint_datatype,
               source_type: :text,
               target_type: :integer
             } = e.details
    end

    test "handles every constraint subtype atom" do
      for subtype <- [
            :constraint_check,
            :constraint_commit_hook,
            :constraint_datatype,
            :constraint_foreign_key,
            :constraint_function,
            :constraint_not_null,
            :constraint_pinned,
            :constraint_primary_key,
            :constraint_rowid,
            :constraint_trigger,
            :constraint_unique,
            :constraint_vtab
          ] do
        e = Error.wrap({:constraint_violation, %{kind: subtype, message: "m"}})
        assert e.type == :constraint_violation
        assert %Error.Constraint{subtype: ^subtype} = e.details
      end
    end

    test "empty details map still wraps cleanly" do
      e = Error.wrap({:constraint_violation, %{kind: :constraint_foreign_key}})
      assert e.type == :constraint_violation
      assert e.message == ""

      assert %Error.Constraint{
               subtype: :constraint_foreign_key,
               table: nil,
               columns: [],
               constraint_name: nil
             } = e.details
    end
  end

  describe "wrap/1 on {:sqlite_failure, map}" do
    test "adds 'SQLite failure:' prefix and preserves both result codes" do
      e =
        Error.wrap(
          {:sqlite_failure,
           %{
             code: 1,
             extended_code: 787,
             message: "cannot start a transaction within a transaction"
           }}
        )

      assert e.type == :sqlite_failure
      assert e.message == "SQLite failure: cannot start a transaction within a transaction"

      assert %Error.SqliteFailure{
               code: 1,
               extended_code: 787,
               message: "cannot start a transaction within a transaction"
             } = e.details
    end

    test "preserves the result codes when the message is nil" do
      e = Error.wrap({:sqlite_failure, %{code: 5, extended_code: 5, message: nil}})
      assert e.type == :sqlite_failure

      assert %Error.SqliteFailure{code: 5, extended_code: 5, message: nil} = e.details
    end
  end

  describe "wrap/1 on {:sql_input_error, details_map}" do
    test "preserves code, message, sql, and offset" do
      input_err = %{
        message: "near \"SELCT\": syntax error",
        code: 1,
        sql: "SELCT 1",
        offset: 0
      }

      e = Error.wrap({:sql_input_error, input_err})
      assert e.type == :sql_input_error
      assert e.message == "near \"SELCT\": syntax error"

      assert %Error.Input{
               code: 1,
               message: "near \"SELCT\": syntax error",
               sql: "SELCT 1",
               offset: 0
             } = e.details
    end

    test "missing keys default to nil" do
      e = Error.wrap({:sql_input_error, %{message: "boom"}})
      assert %Error.Input{message: "boom", code: nil, sql: nil, offset: nil} = e.details
    end
  end

  describe "wrap/1 on the four name-carrying tags" do
    property "rebuilds SQLite's sentence around the name and keeps the name in details" do
      check all(tag <- member_of(@name_tags), name <- object_name(), max_runs: @law_runs) do
        e = Error.wrap({tag, name})

        assert e.type == tag
        assert e.details == %{name: name}
        assert Exception.message(e) == sentence(tag, name)
      end
    end

    test "the four sentences read the way SQLite wrote them" do
      assert Exception.message(Error.wrap({:no_such_table, "users"})) == "no such table: users"

      assert Exception.message(Error.wrap({:no_such_index, "users_email_index"})) ==
               "no such index: users_email_index"

      assert Exception.message(Error.wrap({:table_exists, "users"})) ==
               "table users already exists"

      assert Exception.message(Error.wrap({:index_exists, "users_email_index"})) ==
               "index users_email_index already exists"
    end

    test "the name goes in as SQLite rendered it, qualified or re-quoted" do
      qualified = Error.wrap({:no_such_table, "main.users"})
      assert qualified.details == %{name: "main.users"}
      assert Exception.message(qualified) == "no such table: main.users"

      requoted = Error.wrap({:table_exists, ~s("a b")})
      assert requoted.details == %{name: ~s("a b")}
      assert Exception.message(requoted) == ~s(table "a b" already exists)
    end
  end

  describe "wrap/1 on the refused-parameter tags" do
    test "a count mismatch carries both counts" do
      e = Error.wrap({:invalid_parameter_count, %{expected: 2, provided: 1}})

      assert e.type == :invalid_parameter_count
      assert e.details == %{expected: 2, provided: 1}
      assert is_binary(e.message)
    end

    test "a batch size that is not a batch size carries the value and the minimum" do
      e = Error.wrap({:invalid_batch_size, %{provided: 0, minimum: 1}})

      assert e.type == :invalid_batch_size
      assert e.details == %{provided: 0, minimum: 1}
      assert is_binary(e.message)
    end

    test "a blob parameter whose bytes are not a binary carries its position" do
      e = Error.wrap({:invalid_blob_bytes, %{position: 1, type: :integer}})

      assert e.type == :invalid_blob_bytes
      assert e.details == %{position: 1, type: :integer}
      assert is_binary(e.message)
    end

    test "an unsupported atom carries its position and itself, and the message names both" do
      e = Error.wrap({:unsupported_atom, %{position: 2, atom: :"not ok"}})

      assert e.type == :unsupported_atom
      assert e.details == %{position: 2, atom: :"not ok"}
      assert e.message == ~s(parameter 2 is :"not ok", an atom no SQLite storage class holds)
    end

    test "an unknown and a doubled parameter name carry their token" do
      name = Error.wrap({:invalid_parameter_name, ":foo"})

      assert name.type == :invalid_parameter_name
      assert name.details == %{token: ":foo"}
      assert is_binary(name.message)

      doubled = Error.wrap({:duplicate_parameter_name, ":a"})

      assert doubled.type == :duplicate_parameter_name
      assert doubled.details == %{token: ":a"}
    end
  end

  describe "wrap/1 on generic {tag, msg}" do
    test "preserves tag as type with nil details" do
      e = Error.wrap({:cannot_execute, "SQL contains no statement"})
      assert e.type == :cannot_execute
      assert e.message == "SQL contains no statement"
      assert e.details == nil
    end
  end

  describe "wrap/1 on every other {tag, map} of xqlite's type" do
    property "keeps the tag, the map as it came, and the map's text as the message" do
      check all({tag, map} = reason <- map_reason(), max_runs: @law_runs) do
        e = Error.wrap(reason)

        assert e.type == tag
        assert e.details == map
        assert tag in @worded_tags or e.message == Map.get(map, :message, inspect(reason))
      end
    end

    test "a read-only database keeps SQLite's code and text" do
      map = %{code: 8, message: "attempt to write a readonly database"}
      e = Error.wrap({:read_only_database, map})

      assert e.type == :read_only_database
      assert e.message == "attempt to write a readonly database"
      assert e.details == map
    end
  end

  describe "wrap/1 on atom reason" do
    test "uses atom as both type and message" do
      e = Error.wrap(:connection_closed)
      assert e.type == :connection_closed
      assert e.message == "connection_closed"
      assert e.details == nil
    end

    test "handles :operation_cancelled" do
      e = Error.wrap(:operation_cancelled)
      assert e.type == :operation_cancelled
      assert e.message == "operation_cancelled"
    end
  end

  describe "wrap/1 on tagged tuples with a non-binary payload" do
    test "two-element tuple with a map payload keeps its tag as type and its map as details" do
      e = Error.wrap({:not_a_plain_table, %{table: "v", type: :view}})
      assert e.type == :not_a_plain_table
      assert is_binary(e.message)
      assert e.details == %{table: "v", type: :view}
    end

    test "two-element tuple with an atom payload keeps its tag as type" do
      e = Error.wrap({:unsupported_data_type, :some_weird_type})
      assert e.type == :unsupported_data_type
      assert is_binary(e.message)
      assert e.details == nil
    end
  end

  describe "wrap/1 catch-all" do
    test "inspects arbitrary reasons without crashing" do
      e = Error.wrap(%{some: "weird shape"})
      assert %XqliteEcto3.Error{} = e
      assert is_binary(e.message)
      assert e.type == nil
      assert e.details == nil
    end

    test "inspects raw tuples of unknown shape" do
      e = Error.wrap({:unexpected, 1, 2, 3, 4, 5})
      assert is_binary(e.message)
      assert e.type == nil
    end
  end

  describe "as exception" do
    test "raises as a proper Exception" do
      e = Error.wrap({:no_such_table, "foo"})

      assert_raise XqliteEcto3.Error, fn ->
        raise e
      end
    end

    test "Exception.message/1 returns the message field" do
      e = Error.wrap({:no_such_table, "foo"})
      assert Exception.message(e) == "no such table: foo"
    end
  end

  # The tags and the keys come from xqlite's compiled type, so a reason it adds
  # later is in the domain without an edit here.
  defp map_reason do
    {:ok, types} = Code.Typespec.fetch_types(Xqlite)
    named = for {:type, {name, body, []}} <- types, into: %{}, do: {name, body}
    {:type, _, :union, union} = named.error_reason

    reasons =
      for {:type, _, :tuple, [{:atom, _, tag}, payload]} <- union,
          tag not in @struct_tags,
          keys <- key_lists(payload, named),
          do: {tag, keys}

    gen all({tag, keys} <- member_of(reasons), map <- fixed_map(Map.new(keys, &{&1, fact(&1)}))) do
      {tag, map}
    end
  end

  defp key_lists({:user_type, _, name, []}, named), do: key_lists(named[name], named)

  defp key_lists({:type, _, :union, members}, named),
    do: Enum.flat_map(members, &key_lists(&1, named))

  defp key_lists({:type, _, :map, fields}, _named),
    do: [for({:type, _, _presence, [{:atom, _, key}, _type]} <- fields, do: key)]

  defp key_lists(_no_map, _named), do: []

  defp fact(:message), do: string([0, ?', ?", ?\\, ?a..?z, 0xE9, 0x4E2D, 0x1F600])
  defp fact(_key), do: one_of([integer(), string(:printable, max_length: 8), constant(nil)])

  defp sentence(:no_such_table, name), do: "no such table: " <> name
  defp sentence(:no_such_index, name), do: "no such index: " <> name
  defp sentence(:table_exists, name), do: "table " <> name <> " already exists"
  defp sentence(:index_exists, name), do: "index " <> name <> " already exists"

  # SQLite hands back whatever the statement wrote, so the generator
  # carries what a name can hold and what it never should: nothing at
  # all, spaces, dots, quotes, a NUL byte, bytes that are not UTF-8, and
  # something far longer than any identifier.
  defp object_name do
    one_of([
      constant(""),
      string(:alphanumeric, max_length: 12),
      string(:printable, max_length: 12),
      binary(max_length: 12),
      member_of([
        "  ",
        "main.users",
        "a.b.c",
        ~s("a b"),
        "it's",
        <<"a", 0, "b">>,
        <<0xFF, 0xFE, 0x00>>,
        String.duplicate("n", 300)
      ])
    ])
  end
end
