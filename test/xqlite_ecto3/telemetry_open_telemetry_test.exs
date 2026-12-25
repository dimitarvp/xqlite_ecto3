defmodule XqliteEcto3.Telemetry.OpenTelemetryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias XqliteEcto3.Query
  alias XqliteEcto3.Telemetry.OpenTelemetry, as: Otel

  test "callback events map the query struct's statement to db.query.text" do
    metadata = %{
      conn: nil,
      query: %Query{statement: "SELECT 1"},
      result_class: :ok,
      error_reason: nil
    }

    assert %{
             "db.system.name" => "sqlite",
             "db.operation.name" => "handle_execute",
             "db.query.text" => "SELECT 1"
           } == Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "iodata statements are flattened" do
    metadata = %{query: %Query{statement: ["SELECT ", "1"]}, result_class: :ok}

    assert %{"db.query.text" => "SELECT 1"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "statement-cache events map their sql and dotted operation" do
    attrs =
      Otel.attributes(
        [:xqlite_ecto3, :statement_cache, :hit],
        %{},
        %{sql: "SELECT x FROM t"}
      )

    assert attrs["db.operation.name"] == "statement_cache.hit"
    assert attrs["db.query.text"] == "SELECT x FROM t"
  end

  test "connect events map the database to db.namespace" do
    metadata = %{database: "/data/app.db", result_class: :ok, error_reason: nil}
    attrs = Otel.attributes([:xqlite_ecto3, :connect, :stop], %{}, metadata)

    assert attrs["db.namespace"] == "/data/app.db"
    assert "connect /data/app.db" == Otel.span_name([:xqlite_ecto3, :connect, :stop], metadata)
  end

  property "the span name and db.namespace carry the database only when it is a binary" do
    check all(
            stage <- member_of([:start, :stop, :exception]),
            database <- one_of([constant(nil), scale(term(), &min(&1, 8))]),
            max_runs: 2000
          ) do
      event = [:xqlite_ecto3, :connect, stage]
      metadata = %{database: database}
      name = Otel.span_name(event, metadata)
      attrs = Otel.attributes(event, %{}, metadata)

      if is_binary(database) do
        assert name == "connect " <> database
        assert attrs["db.namespace"] == database
      else
        assert name == "connect"
        refute Map.has_key?(attrs, "db.namespace")
      end
    end
  end

  test "a database given as a map leaves the span name to the operation" do
    metadata = %{database: %{path: "/data/app.db"}}

    assert "connect" == Otel.span_name([:xqlite_ecto3, :connect, :start], metadata)
  end

  test "error results map error.type from the structured reason" do
    reason = {:read_only_database, %{code: 8, message: "nope"}}
    metadata = %{result_class: :error, error_reason: reason}

    assert %{"error.type" => "read_only_database"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "an error that also drops the connection is classified by the error inside" do
    inner = {:constraint_violation, %{kind: :constraint_unique, message: "UNIQUE failed"}}
    metadata = %{result_class: :error, error_reason: {:disconnect, inner}}

    assert %{"error.type" => "constraint_violation"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "a wrapped adapter error is classified by its typed field" do
    metadata = %{
      result_class: :error,
      error_reason: %XqliteEcto3.Error{type: :constraint_violation}
    }

    assert %{"error.type" => "constraint_violation"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "a wrapped error that also drops the connection keeps its typed field" do
    metadata = %{
      result_class: :error,
      error_reason: {:disconnect, %XqliteEcto3.Error{type: :constraint_violation}}
    }

    assert %{"error.type" => "constraint_violation"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "a begin refused by an open transaction names that refusal" do
    metadata = %{result_class: :error, error_reason: {:transaction_status, :transaction}}

    assert %{"error.type" => "transaction_already_started"} =
             Otel.attributes([:xqlite_ecto3, :handle_begin, :stop], %{}, metadata)
  end

  test "a rollback refused by a finished transaction names that refusal" do
    metadata = %{result_class: :error, error_reason: {:transaction_status, :idle}}

    assert %{"error.type" => "transaction_not_started"} =
             Otel.attributes([:xqlite_ecto3, :handle_rollback, :stop], %{}, metadata)
  end

  test "a wrapped error with no typed field falls back to the struct name" do
    metadata = %{result_class: :error, error_reason: %XqliteEcto3.Error{type: nil}}

    assert %{"error.type" => "XqliteEcto3.Error"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end

  test "a foreign struct error still reports the struct name" do
    metadata = %{
      result_class: :error,
      error_reason: %DBConnection.ConnectionError{message: "boom", reason: :error}
    }

    assert %{"error.type" => "DBConnection.ConnectionError"} =
             Otel.attributes([:xqlite_ecto3, :handle_execute, :stop], %{}, metadata)
  end
end
