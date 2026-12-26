defmodule XqliteEcto3.AdapterCallbacksTest do
  use ExUnit.Case, async: true

  alias Ecto.Integration.PoolRepo

  describe "autogenerate/1" do
    test ":id returns nil (SQLite assigns via INTEGER PRIMARY KEY AUTOINCREMENT)" do
      assert XqliteEcto3.autogenerate(:id) == nil
    end

    test ":embed_id returns a generated UUID string" do
      id = XqliteEcto3.autogenerate(:embed_id)
      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)
    end

    test ":binary_id returns a generated UUID string" do
      id = XqliteEcto3.autogenerate(:binary_id)
      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)
    end

    test ":embed_id and :binary_id produce unique values" do
      ids = for _ <- 1..50, do: XqliteEcto3.autogenerate(:embed_id)
      assert Enum.uniq(ids) == ids
    end
  end

  describe "supports_ddl_transaction?/0" do
    test "returns true (SQLite supports transactional DDL)" do
      assert XqliteEcto3.supports_ddl_transaction?() == true
    end
  end

  describe "lock_for_migrations/3" do
    test "simply invokes the given fn (SQLite is single-writer, no advisory lock needed)" do
      assert XqliteEcto3.lock_for_migrations(:meta, [], fn -> :result end) == :result
    end

    test "is transparent to return shape" do
      assert XqliteEcto3.lock_for_migrations(:meta, [], fn -> {:ok, 42} end) == {:ok, 42}
    end
  end

  describe "read_only_transaction/3" do
    setup do
      PoolRepo.query!("DROP TABLE IF EXISTS cb_read_only")
      PoolRepo.query!("CREATE TABLE cb_read_only(a INTEGER)")
      on_exit(fn -> PoolRepo.query!("PRAGMA query_only = 0") end)
    end

    test "refuses a write, needs no write lock, and the connection writes again afterwards" do
      write = fn -> PoolRepo.query("INSERT INTO cb_read_only VALUES (1)") end
      {:ok, lock_holder} = XqliteNIF.open(PoolRepo.config()[:database])
      :ok = XqliteNIF.begin(lock_holder, :immediate)

      assert {:ok, {true, {:error, %XqliteEcto3.Error{type: :read_only_database}}}} =
               XqliteEcto3.read_only_transaction(PoolRepo, [], fn ->
                 {PoolRepo.in_transaction?(), write.()}
               end)

      :ok = XqliteNIF.close(lock_holder)
      assert {:ok, %{num_rows: 1}} = write.()
    end

    test "leaves query_only as it was, however the function ends" do
      read_only = &XqliteEcto3.read_only_transaction(PoolRepo, [], &1)
      rolled_back = fn -> PoolRepo.rollback(:no) end
      deferred = &PoolRepo.transaction(&1, mode: :deferred)
      raising = fn -> read_only.(fn -> raise "no" end) end

      for earlier <- [0, 1],
          {run, ending} <- [
            {fn -> read_only.(fn -> :done end) end, {:ok, :done}},
            {fn -> assert_raise RuntimeError, raising end, %RuntimeError{message: "no"}},
            {fn -> read_only.(rolled_back) end, {:error, :no}},
            {fn -> read_only.(fn -> deferred.(rolled_back) end) end, {:error, :rollback}},
            {fn -> deferred.(fn -> read_only.(rolled_back) end) end, {:error, :rollback}}
          ] do
        PoolRepo.query!("PRAGMA query_only = #{earlier}")
        assert run.() == ending
        assert %{rows: [[^earlier]]} = PoolRepo.query!("PRAGMA query_only")
      end
    end
  end

  describe "loaders/2" do
    test ":boolean loader decodes 0 and 1" do
      [decoder | _] = XqliteEcto3.loaders(:boolean, :boolean)
      assert decoder.(0) == {:ok, false}
      assert decoder.(1) == {:ok, true}
      assert decoder.(nil) == {:ok, nil}
    end

    test ":boolean loader refuses non-0/1 values with the loader contract's :error" do
      [decoder | _] = XqliteEcto3.loaders(:boolean, :boolean)

      # Ecto's loader contract is {:ok, v} | :error — an error TUPLE has no
      # clause in Ecto.Type.process_loaders/3 and crashes the load.
      assert decoder.(2) == :error
      assert decoder.("true") == :error
    end

    test ":naive_datetime loader parses ISO 8601 strings" do
      [decoder | _] = XqliteEcto3.loaders(:naive_datetime, :naive_datetime)
      assert {:ok, %NaiveDateTime{year: 2024}} = decoder.("2024-06-15T14:30:45")
    end

    test ":naive_datetime loader passes through already-parsed values" do
      [decoder | _] = XqliteEcto3.loaders(:naive_datetime, :naive_datetime)
      value = ~N[2024-06-15 14:30:45]
      assert decoder.(value) == {:ok, value}
    end

    test ":naive_datetime loader passes unparseable strings through for upstream handling" do
      [decoder | _] = XqliteEcto3.loaders(:naive_datetime, :naive_datetime)
      assert decoder.("not a datetime") == {:ok, "not a datetime"}
    end

    test ":utc_datetime loader parses ISO 8601 strings with offset" do
      [decoder | _] = XqliteEcto3.loaders(:utc_datetime, :utc_datetime)
      assert {:ok, %DateTime{}} = decoder.("2024-06-15T14:30:45Z")
    end

    test ":date loader parses ISO 8601 date strings" do
      [decoder | _] = XqliteEcto3.loaders(:date, :date)
      assert decoder.("2024-06-15") == {:ok, ~D[2024-06-15]}
    end

    test ":time loader parses ISO 8601 time strings" do
      [decoder | _] = XqliteEcto3.loaders(:time, :time)
      assert decoder.("14:30:45") == {:ok, ~T[14:30:45]}
    end

    test ":decimal loader parses strings, integers, and floats" do
      [decoder | _] = XqliteEcto3.loaders(:decimal, :decimal)
      assert {:ok, d1} = decoder.("123.456")
      assert Decimal.equal?(d1, Decimal.new("123.456"))
      assert {:ok, d2} = decoder.(42)
      assert Decimal.equal?(d2, Decimal.new(42))
      assert {:ok, d3} = decoder.(3.14)
      assert Decimal.equal?(d3, Decimal.from_float(3.14))
      assert decoder.(nil) == {:ok, nil}
    end

    test ":uuid loader converts string UUIDs to raw binary" do
      [decoder | _] = XqliteEcto3.loaders(:uuid, :uuid)
      uuid = Ecto.UUID.generate()
      assert {:ok, raw} = decoder.(uuid)
      assert byte_size(raw) == 16
    end

    test ":uuid loader passes nil through" do
      [decoder | _] = XqliteEcto3.loaders(:uuid, :uuid)
      assert decoder.(nil) == {:ok, nil}
    end

    test ":map loader decodes JSON strings" do
      [decoder | _] = XqliteEcto3.loaders(:map, :map)
      assert decoder.(~s|{"k":"v"}|) == {:ok, %{"k" => "v"}}
    end

    test ":map loader passes invalid JSON through" do
      [decoder | _] = XqliteEcto3.loaders(:map, :map)
      assert decoder.("not json") == {:ok, "not json"}
    end

    test "{:array, _} loader decodes JSON arrays" do
      [decoder | _] = XqliteEcto3.loaders({:array, :string}, {:array, :string})
      assert decoder.(~s|["a","b"]|) == {:ok, ["a", "b"]}
    end

    test "unknown type returns [type] without custom loader" do
      assert XqliteEcto3.loaders(:string, :string) == [:string]
    end
  end

  describe "dumpers/2" do
    test ":boolean dumper encodes true and false" do
      [_type, encoder] = XqliteEcto3.dumpers(:boolean, :boolean)
      assert encoder.(true) == {:ok, 1}
      assert encoder.(false) == {:ok, 0}
    end

    test ":boolean dumper passes through other values (for unusual pipelines)" do
      [_type, encoder] = XqliteEcto3.dumpers(:boolean, :boolean)
      assert encoder.(nil) == {:ok, nil}
    end

    test ":uuid dumper preserves string form" do
      [encoder] = XqliteEcto3.dumpers(:uuid, :uuid)
      uuid = Ecto.UUID.generate()
      assert encoder.(uuid) == {:ok, uuid}
    end

    test ":uuid dumper converts raw binary to string form" do
      [encoder] = XqliteEcto3.dumpers(:uuid, :uuid)
      uuid = Ecto.UUID.generate()
      {:ok, raw} = Ecto.UUID.dump(uuid)
      assert encoder.(raw) == {:ok, uuid}
    end

    test ":uuid dumper passes nil through" do
      [encoder] = XqliteEcto3.dumpers(:uuid, :uuid)
      assert encoder.(nil) == {:ok, nil}
    end

    test "unknown type returns [type] without custom dumper" do
      assert XqliteEcto3.dumpers(:string, :string) == [:string]
    end
  end

  # Under `:binary` storage an `Ecto.UUID` field follows the setting the way a
  # `:binary_id` field does, and the chain stays one adapter function: the 16
  # bytes are wrapped so SQLite stores a BLOB whatever the bytes are.
  describe "dumpers/2 for :uuid under :binary storage" do
    setup do
      prior = Application.get_env(:xqlite_ecto3, :binary_id_storage)
      Application.put_env(:xqlite_ecto3, :binary_id_storage, :binary)

      on_exit(fn -> restore_binary_id_storage(prior) end)

      :ok
    end

    test ":uuid dumper wraps the bytes of the string form" do
      [encoder] = XqliteEcto3.dumpers(:uuid, Ecto.UUID)
      uuid = Ecto.UUID.generate()

      assert encoder.(uuid) == {:ok, %Xqlite.Blob{bytes: Ecto.UUID.dump!(uuid)}}
    end

    test ":uuid dumper wraps raw binary as it is" do
      [encoder] = XqliteEcto3.dumpers(:uuid, Ecto.UUID)
      {:ok, raw} = Ecto.UUID.dump(Ecto.UUID.generate())

      assert encoder.(raw) == {:ok, %Xqlite.Blob{bytes: raw}}
    end

    test ":uuid dumper passes nil through" do
      [encoder] = XqliteEcto3.dumpers(:uuid, Ecto.UUID)
      assert encoder.(nil) == {:ok, nil}
    end
  end

  defp restore_binary_id_storage(nil) do
    Application.delete_env(:xqlite_ecto3, :binary_id_storage)
  end

  defp restore_binary_id_storage(mode) do
    Application.put_env(:xqlite_ecto3, :binary_id_storage, mode)
  end

  describe "dump_cmd/3" do
    test "reports the unsupported command as output and a non-zero exit status" do
      assert {output, 127} = XqliteEcto3.dump_cmd(["--schema-only"], [], database: "db.sqlite3")
      assert is_binary(output)
    end
  end
end
