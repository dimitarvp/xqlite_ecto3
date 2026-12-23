defmodule XqliteEcto3.UpdateAllJoinLawTest do
  @moduledoc """
  A write with a join touches exactly the rows the same query selects,
  with SQLite as the judge of both sides.

  The rows cover a partner, two partners, no partner and a NULL reference.
  Every run writes a marker no earlier run used, so the rows it wrote are
  told apart without a reset.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  defmodule Row do
    use Ecto.Schema

    schema "update_join_rows" do
      field(:ref, :integer)
      field(:flag, :integer)
      field(:marker, :integer)
    end
  end

  @law_runs 2000
  @other_kinds [:left, :right, :full, :inner_lateral, :left_lateral, :cross_lateral]

  setup do
    TestRepo.query!(
      "CREATE TABLE update_join_rows (id INTEGER PRIMARY KEY, ref INTEGER, flag INTEGER, marker INTEGER)"
    )

    TestRepo.query!("CREATE TABLE update_join_partners (ref INTEGER, flag INTEGER)")

    rows = for ref <- [1, 2, 3, nil], flag <- 0..2, do: %{ref: ref, flag: flag}
    partners = [%{ref: 1, flag: 0}, %{ref: 2, flag: 1}, %{ref: 2, flag: 2}]
    TestRepo.insert_all(Row, rows)
    TestRepo.insert_all("update_join_partners", partners)
    :ok
  end

  test "update_all keeps an or_where behind the join condition" do
    query =
      from(r in Row,
        join: p in "update_join_partners",
        on: p.ref == r.ref,
        where: r.flag == 1,
        or_where: r.flag == 2
      )

    {sql, []} = TestRepo.to_sql(:update_all, update(query, set: [marker: 9]))

    assert sql ==
             ~s|UPDATE "update_join_rows" AS u0 SET "marker" = 9 | <>
               ~s|FROM "update_join_partners" AS u1 | <>
               ~s|WHERE (u1."ref" = u0."ref") AND (((u0."flag" = 1)) OR (u0."flag" = 2))|

    TestRepo.update_all(query, set: [marker: 9])
    assert marked_ids(9) == [2, 3, 5, 6]
  end

  test "update_all with a left join raises and writes nothing" do
    query =
      from(r in Row,
        left_join: p in "update_join_partners",
        on: p.ref == r.ref,
        where: is_nil(p.ref)
      )

    assert_raise Ecto.QueryError, fn -> TestRepo.update_all(query, set: [marker: 9]) end
    assert marked_ids(9) == []
  end

  property "update_all writes the rows its own query selects" do
    check all(
            joins <- list_of(join_kind(), min_length: 1, max_length: 2),
            conditions <- conditions(),
            max_runs: @law_runs
          ) do
      query = joined_query(joins, conditions)
      marker = System.unique_integer([:positive])
      TestRepo.update_all(query, set: [marker: marker])

      assert marked_ids(marker) == ids(query)
    end
  end

  property "update_all with a join of any other kind raises and writes nothing" do
    check all(
            joins <- list_of(join_kind(), max_length: 2),
            position <- integer(0..length(joins)),
            other_kind <- member_of(@other_kinds),
            conditions <- conditions(),
            max_runs: @law_runs
          ) do
      query = joins |> List.insert_at(position, other_kind) |> joined_query(conditions)
      marker = System.unique_integer([:positive])

      assert_raise Ecto.QueryError, fn ->
        TestRepo.update_all(query, set: [marker: marker])
      end

      assert marked_ids(marker) == []
    end
  end

  property "delete_all deletes the rows its own query selects" do
    all_ids = ids(Row)

    check all(
            joins <- list_of(join_kind(), min_length: 1, max_length: 2),
            conditions <- conditions(),
            max_runs: @law_runs
          ) do
      query = joined_query(joins, conditions)
      selected = ids(query)

      {:error, left} =
        TestRepo.transaction(fn ->
          TestRepo.delete_all(query)
          TestRepo.rollback(ids(Row))
        end)

      assert left == all_ids -- selected
    end
  end

  defp join_kind, do: member_of([:cross, {:inner, :ref}, {:inner, :flag}])

  defp conditions do
    connective = member_of([:where, :or_where])
    side = member_of([:row, :partner])
    column = member_of([:ref, :flag])

    list_of({connective, side, column, integer(0..3)}, max_length: 4)
  end

  defp joined_query(joins, conditions) do
    joined = Enum.reduce(joins, Row, &join_partner/2)
    Enum.reduce(conditions, joined, &add_condition/2)
  end

  defp join_partner(:cross, query), do: join(query, :cross, [r], p in "update_join_partners")

  defp join_partner({:inner, column}, query) do
    join(query, :inner, [r], p in "update_join_partners", on: p.ref == field(r, ^column))
  end

  defp join_partner(other_kind, query) do
    join(query, other_kind, [r], p in "update_join_partners", on: p.ref == r.ref)
  end

  defp add_condition({:where, side, column, value}, query) do
    where(query, ^equals(side, column, value))
  end

  defp add_condition({:or_where, side, column, value}, query) do
    or_where(query, ^equals(side, column, value))
  end

  defp equals(:row, column, value), do: dynamic([r], field(r, ^column) == ^value)
  defp equals(:partner, column, value), do: dynamic([..., p], field(p, ^column) == ^value)

  defp marked_ids(marker), do: Row |> where(marker: ^marker) |> ids()

  defp ids(query) do
    query |> select([r], r.id) |> TestRepo.all() |> Enum.uniq() |> Enum.sort()
  end
end
