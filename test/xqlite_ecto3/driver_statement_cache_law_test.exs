defmodule XqliteEcto3.DriverStatementCacheLawTest do
  @moduledoc """
  The statements a connection caches never grow the driver's state.

  DBConnection keeps that state in an ETS table and copies all of it out
  and back in around every callback, so each query pays for every word
  the state holds. The cached statements therefore live in a table of
  their own, and the state holds its reference.

  The generated count runs past the 50 statements the cache holds, so
  the domain covers an empty cache, a filling one and one that evicts.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import XqliteEcto3.DriverHelper, only: [connect!: 1]

  alias XqliteEcto3.Driver
  alias XqliteEcto3.Query

  @law_runs 2000

  property "the driver's state is the same size however many statements ran" do
    state = connect!([])
    size_with_none = :erts_debug.flat_size(state)

    check all(count <- integer(0..60), max_runs: @law_runs) do
      after_all = Enum.reduce(1..count//1, state, &run_distinct_statement/2)

      assert :erts_debug.flat_size(after_all) == size_with_none
    end
  end

  defp run_distinct_statement(n, state) do
    query = %Query{statement: "SELECT #{n}"}
    assert {:ok, _query, %{rows: [[^n]]}, state} = Driver.handle_execute(query, [], [], state)
    state
  end
end
