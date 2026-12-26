defmodule XqliteEcto3.CteUnionTest do
  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  defmodule CU do
    use XqliteEcto3.TestSchemas.StandardUser, table: "cte_users"
  end

  setup_all do
    create_table!("cte_users", user_columns())
  end

  setup do
    clear_table!("cte_users")

    for {name, age} <- [{"Alice", 30}, {"Bob", 25}, {"Carol", 35}] do
      {:ok, _} = Repo.insert(CU.changeset(%CU{}, %{name: name, age: age}))
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Union
  # ---------------------------------------------------------------------------

  test "union combines two queries without duplicates" do
    young = from(u in CU, where: u.age < 30, select: u.name)
    old = from(u in CU, where: u.age > 28, select: u.name)

    results = Repo.all(union(young, ^old)) |> Enum.sort()
    assert results == ["Alice", "Bob", "Carol"]
  end

  test "union_all includes duplicates" do
    low = from(u in CU, where: u.age <= 30, select: u.name)
    high = from(u in CU, where: u.age >= 30, select: u.name)

    results = Repo.all(union_all(low, ^high)) |> Enum.sort()
    # Alice (30) appears in both
    assert results == ["Alice", "Alice", "Bob", "Carol"]
  end

  # ---------------------------------------------------------------------------
  # Intersect
  # ---------------------------------------------------------------------------

  test "intersect returns common rows" do
    low = from(u in CU, where: u.age <= 30, select: u.name)
    high = from(u in CU, where: u.age >= 30, select: u.name)

    results = Repo.all(intersect(low, ^high))
    assert results == ["Alice"]
  end

  # ---------------------------------------------------------------------------
  # Except
  # ---------------------------------------------------------------------------

  test "except removes matching rows" do
    all_users = from(u in CU, select: u.name)
    old = from(u in CU, where: u.age >= 30, select: u.name)

    results = Repo.all(except(all_users, ^old))
    assert results == ["Bob"]
  end

  # ---------------------------------------------------------------------------
  # Operands of a combination
  # ---------------------------------------------------------------------------

  test "an operand's own limit leaves the other operand whole" do
    names = from(u in CU, select: u.name)
    first = from(u in CU, select: u.name, order_by: u.name, limit: 1)

    results = Repo.all(union_all(names, ^first)) |> Enum.sort()
    assert results == ["Alice", "Alice", "Bob", "Carol"]
  end

  test "an operand that is itself a combination is evaluated as a unit" do
    names = from(u in CU, select: u.name)

    results = Repo.all(union_all(names, ^except(names, ^names))) |> Enum.sort()
    assert results == ["Alice", "Bob", "Carol"]
  end

  test "an operand has a CTE of its own" do
    names = from(u in CU, select: u.name)
    young = from(u in CU, where: u.age < 30, select: %{name: u.name})
    operand = "young" |> with_cte("young", as: ^young) |> select([y], y.name)

    results = Repo.all(union_all(names, ^operand)) |> Enum.sort()
    assert results == ["Alice", "Bob", "Bob", "Carol"]
  end

  test "an operand is distinct on a column" do
    names = from(u in CU, select: u.name)
    operand = from(u in CU, distinct: u.age, select: u.name)

    results = Repo.all(union_all(names, ^operand)) |> Enum.sort()
    assert results == ["Alice", "Alice", "Bob", "Bob", "Carol", "Carol"]
  end

  @operators [:union, :union_all, :except, :intersect]
  @clauses for direction <- [:asc, :desc],
               offset <- [[], [offset: 1]],
               limit <- [[], [limit: 0], [limit: 2]],
               do: [order_by: direction] ++ offset ++ limit

  property "a combined query answers the rows its operands and operators describe" do
    Repo.query!("CREATE TABLE numbers (n INTEGER)")

    check all(
            stored <- list_of(integer(0..4), max_length: 6),
            combined <- combined(2),
            max_runs: 2000
          ) do
      Repo.query!("DELETE FROM numbers")
      Repo.insert_all("numbers", for(n <- stored, do: %{n: n}))

      assert Enum.sort(Repo.all(to_query(combined))) == Enum.sort(rows(combined, stored))
    end
  end

  defp combined(levels, operators \\ @operators) do
    clauses = one_of([constant([]), member_of(@clauses)])
    tuple({list_of(integer(0..4), max_length: 4), combinations(levels, operators), clauses})
  end

  defp combinations(0, _operators), do: constant([])

  defp combinations(levels, operators) do
    operators
    |> member_of()
    |> bind(fn operator ->
      nested = one_of([combined(levels - 1), combined(levels - 1, [operator])])
      tuple({constant(operator), nested})
    end)
    |> list_of(max_length: 2)
  end

  defp to_query({picked, combinations, clauses}) do
    first = from(t in "numbers", where: t.n in ^picked, select: t.n)

    combinations
    |> Enum.reduce(first, fn {operator, operand}, query ->
      %{query | combinations: query.combinations ++ [{operator, to_query(operand)}]}
    end)
    |> then(&Enum.reduce(clauses, &1, fn clause, query -> add_clause(clause, query) end))
  end

  defp add_clause({:order_by, direction}, query),
    do: order_by(query, [{^direction, fragment("1")}])

  defp add_clause({:offset, count}, query), do: offset(query, ^count)
  defp add_clause({:limit, count}, query), do: limit(query, ^count)

  defp rows({picked, combinations, clauses}, stored) do
    combinations
    |> Enum.reduce(Enum.filter(stored, &(&1 in picked)), fn {operator, operand}, left ->
      combine(operator, left, rows(operand, stored))
    end)
    |> then(&Enum.reduce(clauses, &1, fn clause, rows -> apply_clause(clause, rows) end))
  end

  defp combine(:union, left, right), do: Enum.uniq(left ++ right)
  defp combine(:union_all, left, right), do: left ++ right
  defp combine(:except, left, right), do: Enum.uniq(left) -- right
  defp combine(:intersect, left, right), do: Enum.filter(Enum.uniq(left), &(&1 in right))

  defp apply_clause({:order_by, direction}, rows), do: Enum.sort(rows, direction)
  defp apply_clause({:offset, count}, rows), do: Enum.drop(rows, count)
  defp apply_clause({:limit, count}, rows), do: Enum.take(rows, count)

  # ---------------------------------------------------------------------------
  # CTE (Common Table Expression)
  # ---------------------------------------------------------------------------

  test "CTE with named query" do
    young_cte = from(u in CU, where: u.age < 35, select: %{name: u.name, age: u.age})

    query =
      CU
      |> with_cte("young", as: ^young_cte)
      |> join(:inner, [u], y in "young", on: u.name == y.name)
      |> select([u, y], {u.name, u.age})
      |> order_by([u], u.name)

    results = Repo.all(query)
    assert results == [{"Alice", 30}, {"Bob", 25}]
  end

  test "CTE referenced in from" do
    young_cte = from(u in CU, where: u.age < 35, select: %{name: u.name, age: u.age})

    query =
      "young"
      |> with_cte("young", as: ^young_cte)
      |> select([y], y.name)
      |> order_by([y], y.name)

    results = Repo.all(query)
    assert results == ["Alice", "Bob"]
  end

  test "a CTE that deletes raises" do
    gone = from(u in CU, where: u.age < 30, select: %{name: u.name})
    query = "gone" |> with_cte("gone", as: ^gone, operation: :delete_all) |> select([g], g.name)

    assert_raise Ecto.QueryError, fn -> Repo.all(query) end
  end

  property "a CTE of any operation other than :all raises, whichever query carries it" do
    check all(
            operation <- member_of([:delete_all, :update_all]),
            carrier <- member_of([:all, :subquery, :update_all, :delete_all]),
            max_runs: 2000
          ) do
      changes = if operation == :update_all, do: [set: [age: 1]], else: []
      written = from(u in CU, update: ^changes, select: %{name: u.name})
      query = with_cte(CU, "written", as: ^written, operation: operation)

      assert_raise Ecto.QueryError, fn -> run_carrier(query, carrier) end
    end
  end

  defp run_carrier(query, :subquery), do: Repo.all(from(s in subquery(query), select: s.id))
  defp run_carrier(query, :update_all), do: Repo.update_all(query, set: [age: 1])
  defp run_carrier(query, operation), do: apply(Repo, operation, [query])

  test "a recursive CTE is read from an operand of the same operator, never from a subquery" do
    first = from(u in CU, where: u.name == "Alice", select: %{n: 1})
    next = from(c in "counter", where: c.n < 2, select: %{n: c.n + 1})

    assert first |> union_all(^limit(first, 1)) |> union_all(^next) |> count() == [1, 1, 2, 2]
    assert count(union_all(first, ^union_all(next, ^next))) == [1, 2, 2]

    for operand <- [
          order_by(next, fragment("1")),
          limit(next, 1),
          offset(next, 1),
          distinct(next, [c], c.n),
          with_cte(next, "other", as: ^first),
          union(next, ^next),
          union_all(first, ^union(first, ^next))
        ] do
      assert_raise Ecto.QueryError, fn -> count(union_all(first, ^operand)) end
    end
  end

  defp count(cte) do
    from(c in "counter", select: c.n, order_by: c.n)
    |> recursive_ctes(true)
    |> with_cte("counter", as: ^cte)
    |> Repo.all()
  end
end
