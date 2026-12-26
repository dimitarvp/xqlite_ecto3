defmodule XqliteEcto3.FkConstraintDefaultConfigTest do
  @moduledoc """
  Without the option `rich_fk_diagnostics` the diagnosis runs and names the
  constraint. With `rich_fk_diagnostics: false`, SQLite's generic FK
  error names no constraint, so `to_constraints/2` must return `[]` and let
  ecto_sql re-raise the structured error. A nil constraint name instead
  crashed Ecto's suffix/prefix/regex matching and rendered `* nil` advice.
  The main suite's repos set the option, which is why this file boots its
  own repo.
  """
  use ExUnit.Case, async: true

  import Ecto.Changeset

  defmodule PlainRepo do
    use Ecto.Repo, otp_app: :xqlite_ecto3, adapter: XqliteEcto3
  end

  defmodule Child do
    use Ecto.Schema

    schema "fk_plain_child" do
      field(:parent_id, :integer)
    end
  end

  defmodule Parent do
    use Ecto.Schema

    schema "fk_plain_parent" do
      has_many(:children, Child, foreign_key: :parent_id)
    end
  end

  setup context do
    db =
      Path.join(
        System.tmp_dir!(),
        "xqlite_ecto3_fk_plain_#{System.pid()}_#{:erlang.unique_integer([:positive])}.db"
      )

    options = context |> Map.take([:rich_fk_diagnostics, :diagnostics_budget_ms]) |> Map.to_list()
    start_supervised!({PlainRepo, [database: db, pool_size: 1] ++ options})

    PlainRepo.query!("CREATE TABLE fk_plain_parent (id INTEGER PRIMARY KEY)")

    PlainRepo.query!(
      "CREATE TABLE fk_plain_child (id INTEGER PRIMARY KEY, " <>
        "parent_id INTEGER REFERENCES fk_plain_parent(id))"
    )

    on_exit(fn -> for suffix <- ["", "-wal", "-shm"], do: File.rm(db <> suffix) end)
    :ok
  end

  test "without the option, a violated foreign_key_constraint is a changeset error" do
    cs = %Child{} |> change(parent_id: 999) |> foreign_key_constraint(:parent_id)

    assert {:error, %Ecto.Changeset{errors: [parent_id: {_message, meta}]}} =
             PlainRepo.insert(cs)

    assert meta[:constraint] == :foreign
    assert meta[:constraint_name] == "fk_plain_child_parent_id_fkey"
  end

  @tag diagnostics_budget_ms: 1
  test "a write that ran longer than its allowance is not run a second time" do
    slow_write =
      "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000000) " <>
        "INSERT INTO fk_plain_child (parent_id) SELECT 999 FROM n"

    assert {:error, %XqliteEcto3.Error{details: details}} = PlainRepo.query(slow_write)

    assert %XqliteEcto3.Error.Constraint{
             subtype: :constraint_foreign_key,
             fk_violations: [],
             fk_diagnostics: {:unavailable, {:too_slow_to_run_again, durations}}
           } = details

    assert %{first_run_ms: first_run_ms, allowance_ms: 1} = durations
    assert first_run_ms > 1
  end

  @tag rich_fk_diagnostics: false
  test "with the option off, a violated foreign_key_constraint raises undiagnosed" do
    cs = %Child{} |> change(parent_id: 999) |> foreign_key_constraint(:parent_id)

    err = assert_raise XqliteEcto3.Error, fn -> PlainRepo.insert(cs) end

    assert %XqliteEcto3.Error{
             type: :constraint_violation,
             details: %XqliteEcto3.Error.Constraint{
               subtype: :constraint_foreign_key,
               fk_diagnostics: :not_run
             }
           } = err
  end

  @tag rich_fk_diagnostics: false
  test "an FK violation surfaces the structured error, not a nil-name constraint" do
    cs = change(%Child{}, parent_id: 999)

    err = assert_raise XqliteEcto3.Error, fn -> PlainRepo.insert(cs) end

    assert %XqliteEcto3.Error{
             type: :constraint_violation,
             details: %XqliteEcto3.Error.Constraint{subtype: :constraint_foreign_key}
           } = err
  end

  @tag rich_fk_diagnostics: false
  test "a declared foreign_key_constraint with match: :suffix does not crash" do
    cs =
      %Child{}
      |> change(parent_id: 999)
      |> foreign_key_constraint(:parent_id, name: "_fkey", match: :suffix)

    assert_raise XqliteEcto3.Error, fn -> PlainRepo.insert(cs) end
  end

  @tag rich_fk_diagnostics: false
  test "no_assoc_constraint on a still-referenced parent surfaces the structured error" do
    PlainRepo.query!("INSERT INTO fk_plain_parent (id) VALUES (1)")
    PlainRepo.query!("INSERT INTO fk_plain_child (id, parent_id) VALUES (1, 1)")

    cs = %Parent{id: 1} |> change() |> no_assoc_constraint(:children)

    err = assert_raise XqliteEcto3.Error, fn -> PlainRepo.delete(cs) end

    assert err.details.subtype == :constraint_foreign_key
  end
end
