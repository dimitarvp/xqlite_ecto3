defmodule XqliteEcto3.UpdateAllJoinLawTest do
  @moduledoc """
  A write with a join touches exactly the rows the same query selects and
  returns only their own fields, with SQLite as the judge of both sides.

  The rows cover a partner, two partners, no partner and a NULL reference.
  Their primary key's column has another name than its field.
  Every run writes a marker no earlier run used, so the rows it wrote are
  told apart without a reset.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  defmodule Row do
    use Ecto.Schema

    @primary_key {:id, :id, autogenerate: true, source: :row_id}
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
      "CREATE TABLE update_join_rows (row_id INTEGER PRIMARY KEY, ref INTEGER, flag INTEGER, marker INTEGER)"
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

  test "update_all binds a values list that follows a join with a parameter" do
    listed = [%{id: 2, marker: 20}, %{id: 3, marker: 30}]

    query =
      from(r in Row,
        join: p in "update_join_partners",
        on: p.ref == r.ref and p.ref == ^1,
        join: v in values(listed, %{id: :integer, marker: :integer}),
        on: v.id == r.id,
        where: r.flag <= ^2,
        update: [set: [marker: v.marker]]
      )

    assert TestRepo.update_all(query, []) == {2, nil}
    assert %{1 => nil, 2 => 20, 3 => 30} = markers()
  end

  test "update_all increments a column the joined table has too" do
    query =
      from(r in Row,
        join: p in "update_join_partners",
        on: p.ref == r.ref,
        where: p.flag == 0,
        select: {r.id, r.flag}
      )

    {3, returned} = TestRepo.update_all(query, inc: [flag: 5])
    assert Enum.sort(returned) == [{1, 5}, {2, 6}, {3, 7}]
  end

  test "a select: of a joined table's field raises and writes nothing" do
    query =
      from(r in Row,
        join: p in "update_join_partners",
        on: p.ref == r.ref,
        select: {r.id, p.flag}
      )

    assert_raise Ecto.QueryError, fn -> write(:update_all, query) end
    assert_raise Ecto.QueryError, fn -> write(:delete_all, query) end
    assert markers() == Map.new(1..12, &{&1, nil})
  end

  test "a select: takes an interval's count from the written row, never from a joined one" do
    query = Row |> where(id: 2) |> then(&join_partner({:inner, :ref}, &1))
    own = select(query, [r], date_add(^~D[2026-01-01], r.flag, "day"))
    joined = select(query, [r, p], date_add(^~D[2026-01-01], p.flag, "day"))

    assert_raise Ecto.QueryError, fn -> write(:update_all, joined) end
    assert_raise Ecto.QueryError, fn -> write(:delete_all, joined) end
    assert write(:update_all, own) == {1, [~D[2026-01-02]]}
  end

  test "a select: takes the written table's column by a string name" do
    query = Row |> where(id: 2) |> select([r], {field(r, ^"row_id"), field(r, ^"marker")})

    assert write(:update_all, query) == {1, [{2, 9}]}
    assert write(:delete_all, query) == {1, [{2, 9}]}
  end

  test "delete_all with a join names the primary key by its column" do
    {sql, []} = TestRepo.to_sql(:delete_all, joined_query([{:inner, :ref}], []))

    assert sql =~
             ~r/\ADELETE FROM "update_join_rows" WHERE "row_id" IN \(SELECT u0\."row_id" FROM /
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

  property "update_all with values lists writes the values its own query selects" do
    listed_ids = map(list_of(integer(1..6), min_length: 1, max_length: 8), &Enum.uniq/1)

    check all(
            flags <- list_of(integer(0..2), max_length: 2),
            lists <- list_of(listed_ids, min_length: 1, max_length: 2),
            limit <- integer(1..3),
            max_runs: @law_runs
          ) do
      joined = Enum.reduce(flags, Row, &join_flagged/2)
      query = lists |> Enum.reduce(joined, &join_values/2) |> where([r], r.flag < ^limit)
      selected = query |> select([r, ..., v], {r.id, v.marker}) |> TestRepo.all() |> Map.new()
      expected = Map.merge(markers(), selected)

      query |> update([..., v], set: [marker: v.marker]) |> TestRepo.update_all([])
      assert markers() == expected
    end
  end

  property "a select: of the written rows' own fields returns what the same query selects" do
    check all(
            operation <- member_of([:update_all, :delete_all]),
            joins <- list_of(join_kind(), min_length: 1, max_length: 2),
            conditions <- conditions(),
            max_runs: @law_runs
          ) do
      query = joins |> joined_query(conditions) |> select([r], {r.id, r.ref, r.flag})
      selected = query |> TestRepo.all() |> Enum.uniq() |> Enum.sort()

      {:error, {_count, returned}} =
        TestRepo.transaction(fn -> operation |> write(query) |> TestRepo.rollback() end)

      assert Enum.sort(returned) == selected
    end
  end

  property "a select: of a field of any joined source raises" do
    check all(
            operation <- member_of([:update_all, :delete_all]),
            kinds <- list_of(member_of([:table, :schema, :subquery, :values]), length: 1..3),
            position <- member_of([:first, :last]),
            max_runs: @law_runs
          ) do
      query = kinds |> Enum.reduce(Row, &join_source/2) |> select_joined(position)

      assert_raise Ecto.QueryError, fn -> write(operation, query) end
    end
  end

  defp write(:update_all, query), do: TestRepo.update_all(query, set: [marker: 9])
  defp write(:delete_all, query), do: TestRepo.delete_all(query)

  defp join_flagged(flag, query) do
    join(query, :inner, [r], p in "update_join_partners", on: p.ref == r.ref and p.flag >= ^flag)
  end

  defp join_values(ids, query) do
    round = System.unique_integer([:positive])
    listed = for id <- ids, do: %{id: id, marker: round * 10 + id}
    types = %{id: :integer, marker: :integer}
    join(query, :inner, [r], v in values(listed, types), on: v.id == r.id)
  end

  defp join_source(:values, query) do
    join(query, :inner, [r], v in values([%{ref: 1}], %{ref: :integer}), on: v.ref == r.ref)
  end

  defp join_source(:table, query), do: join_partner({:inner, :ref}, query)
  defp join_source(:schema, query), do: join(query, :inner, [r], o in Row, on: o.ref == r.ref)

  defp join_source(:subquery, query) do
    partners = from(p in "update_join_partners", select: %{ref: p.ref})
    join(query, :inner, [r], s in subquery(partners), on: s.ref == r.ref)
  end

  defp select_joined(query, :first), do: select(query, [r, s], {r.id, coalesce(s.ref, 0)})
  defp select_joined(query, :last), do: select(query, [r, ..., s], {r.id, coalesce(s.ref, 0)})

  defp markers, do: Row |> select([r], {r.id, r.marker}) |> TestRepo.all() |> Map.new()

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
