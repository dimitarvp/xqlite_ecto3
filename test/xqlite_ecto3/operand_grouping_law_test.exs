defmodule XqliteEcto3.OperandGroupingLawTest do
  @moduledoc """
  An expression built from nested operators answers what its Elixir form
  says, wherever the adapter writes it. SQLite is the oracle: the same
  operator tree is rendered a second time with every node in
  parentheses, so no precedence rule can rebind it. Ecto refuses a
  subquery in an `update`, so the trees of an increment hold none.
  """

  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  @law_runs 2000
  @row_ids 1..4
  @columns [:a, :b, :x, :y, :z]
  @lists [:literal, :parameter, :subquery, :json]
  @units ~w(year month week day hour minute second millisecond microsecond)
  @start ~N[2026-01-01 00:00:00]
  @fragments ["? * 2", "10 - ?", "- ?", "? || 'x'", "NOT ?", "? IS NULL"]
  @operators [
    ==: "=",
    !=: "!=",
    <=: "<=",
    >=: ">=",
    <: "<",
    >: ">",
    +: "+",
    -: "-",
    *: "*",
    /: "/",
    and: "AND",
    or: "OR",
    like: "LIKE"
  ]

  setup do
    TestRepo.query!("""
    CREATE TABLE operands (
      id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, x INTEGER, y INTEGER, z INTEGER,
      n INTEGER DEFAULT 5, d TEXT DEFAULT '2026-01-01 00:00:00', list TEXT DEFAULT '[1,2]'
    )
    """)

    TestRepo.query!("""
    INSERT INTO operands (id, a, b, x, y, z)
    VALUES (1, 1, 2, 2, 1, 0), (2, 3, -1, 0, 2, 1), (3, NULL, 5, 1, 0, -2), (4, -4, 3, NULL, 1, 2)
    """)

    :ok
  end

  describe "an operator's operand" do
    test "a comparison with an in on its right" do
      assert [1] ==
               TestRepo.all(from(t in first_row(), where: t.y == t.x in [1, 2], select: t.id))
    end

    test "is_nil of a negation" do
      assert [] == TestRepo.all(from(t in first_row(), where: is_nil(not t.z), select: t.id))
    end

    property "every tree of operators answers as its grouped form" do
      check all(tree <- operator_tree(), max_runs: @law_runs) do
        assert selected("operands", expression(tree)) == answers(grouped(tree))
      end
    end
  end

  describe "an interval's count" do
    test "datetime_add takes a sum as its count of days" do
      sum = TestRepo.all(from(t in first_row(), select: datetime_add(t.d, t.a + t.b, "day")))
      assert sum == TestRepo.all(from(t in first_row(), select: datetime_add(t.d, 3, "day")))
    end

    test "datetime_add takes a sum as its count of weeks" do
      sum = TestRepo.all(from(t in first_row(), select: datetime_add(t.d, t.a + t.b, "week")))
      assert sum == TestRepo.all(from(t in first_row(), select: datetime_add(t.d, 3, "week")))
    end

    property "a tree counts as the number it answers" do
      check all(
              tree <- operator_tree(),
              unit <- member_of(@units),
              id <- member_of(@row_ids),
              max_runs: @law_runs
            ) do
        row = from(t in "operands", where: t.id == ^id)
        count = Enum.at(answers(grouped(tree)), id - 1)

        assert selected(row, later(expression(tree), unit)) == selected(row, later(count, unit))
      end
    end

    test "date_add takes its count from a parent query" do
      moved = dynamic(date_add(^~D[2026-01-01], parent_as(:t).b, "week") > ^~D[2026-01-20])
      late = first_row() |> where(^moved) |> select(1)

      assert [3, 4] ==
               TestRepo.all(from(t in "operands", as: :t, where: exists(late), select: t.id))
    end

    property "a parent query's column counts as it does in its own query" do
      check all(column <- member_of(@columns), unit <- member_of(@units), max_runs: @law_runs) do
        own = dynamic([t], datetime_add(t.d, field(t, ^column), ^unit) > ^@start)

        parent =
          dynamic(datetime_add(parent_as(:t).d, field(parent_as(:t), ^column), ^unit) > ^@start)

        late = first_row() |> where(^parent) |> select(1)

        assert TestRepo.all(from(t in "operands", as: :t, where: exists(late), select: t.id)) ==
                 TestRepo.all(from(t in "operands", where: ^own, select: t.id))
      end
    end
  end

  describe "a fragment's argument" do
    test "a sum" do
      assert [6] == TestRepo.all(from(t in first_row(), select: fragment("? * 2", t.a + t.b)))
    end

    test "a sum typed as a binary, which no cast wraps" do
      typed = from(t in first_row(), select: fragment("? * 2", type(t.a + t.b, :binary)))
      assert [6] == TestRepo.all(typed)
    end

    property "a tree is one operand of the fragment's text" do
      check all(
              tree <- operator_tree(),
              text <- member_of(@fragments),
              typed <- member_of([&Function.identity/1, &as_binary/1]),
              max_runs: @law_runs
            ) do
        expected = text |> String.replace("?", grouped(tree)) |> answers()

        assert selected("operands", in_fragment(text, typed.(expression(tree)))) == expected
      end
    end
  end

  describe "an increment" do
    test "a comparison adds its own answer" do
      TestRepo.update_all(from(t in first_row(), update: [inc: [n: t.x == t.y]]), [])
      assert [5] == TestRepo.all(from(t in first_row(), select: t.n))
    end

    property "a tree adds what it answers" do
      check all(tree <- operator_tree(@lists -- [:subquery]), max_runs: @law_runs) do
        TestRepo.update_all("operands", set: [n: 5])
        expected = answers("n + #{grouped(tree)}")
        TestRepo.update_all("operands", inc: [n: expression(tree)])

        assert answers("n") == expected
      end
    end
  end

  defp operator_tree(lists \\ @lists) do
    @columns
    |> member_of()
    |> tree(fn operand ->
      one_of([
        {member_of(Keyword.keys(@operators)), operand, operand},
        {member_of([:not, :is_nil]), operand},
        {constant(:in), operand, member_of(lists)}
      ])
    end)
    |> scale(&min(&1, 8))
  end

  defp grouped({:in, operand, _list}), do: "(#{grouped(operand)} IN (1, 2))"
  defp grouped({:not, operand}), do: "(NOT #{grouped(operand)})"
  defp grouped({:is_nil, operand}), do: "(#{grouped(operand)} IS NULL)"
  defp grouped({op, left, right}), do: "(#{grouped(left)} #{@operators[op]} #{grouped(right)})"
  defp grouped(column), do: "(#{column})"

  defp expression({:in, operand, list}), do: member(expression(operand), list)
  defp expression({:not, operand}), do: dynamic(not (^expression(operand)))
  defp expression({:is_nil, operand}), do: dynamic(is_nil(^expression(operand)))
  defp expression({op, left, right}), do: operation(op, expression(left), expression(right))
  defp expression(column), do: dynamic([t], field(t, ^column))

  defp member(operand, :literal), do: dynamic(^operand in [1, 2])
  defp member(operand, :parameter), do: dynamic(^operand in ^[1, 2])
  defp member(operand, :json), do: dynamic([t], ^operand in t.list)

  defp member(operand, :subquery) do
    dynamic(^operand in subquery(from(t in "operands", where: t.id in [1, 2], select: t.id)))
  end

  for {op, _sql} <- @operators do
    defp operation(unquote(op), left, right), do: dynamic(unquote(op)(^left, ^right))
  end

  for text <- @fragments do
    defp in_fragment(unquote(text), operand), do: dynamic(fragment(unquote(text), ^operand))
  end

  defp as_binary(operand), do: dynamic(type(^operand, :binary))

  defp later(count, unit) do
    dynamic([t], fragment("?", datetime_add(t.d, ^count, ^unit)))
  end

  defp first_row, do: from(t in "operands", where: t.id == 1)

  defp selected(rows, expression) do
    from(t in rows, order_by: t.id, select: ^%{answer: expression})
    |> TestRepo.all()
    |> Enum.map(&stored(&1.answer))
  end

  defp stored(true), do: 1
  defp stored(false), do: 0
  defp stored(answer), do: answer

  defp answers(sql) do
    TestRepo.query!("SELECT #{sql} FROM operands ORDER BY id").rows |> List.flatten()
  end
end
