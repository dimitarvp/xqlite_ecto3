defmodule XqliteEcto3.JoinConditionLawTest do
  @moduledoc """
  Every join condition is rendered or an error, never left out. A shape the
  adapter does not know, such as the struct Ecto 3.14 used, is an error.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Ecto.Integration.Comment
  alias Ecto.Integration.Post
  alias Ecto.Integration.User
  alias Ecto.Query.Planner
  alias XqliteEcto3.Connection

  @law_runs 2000
  @other_shapes [
    %Ecto.Query.QueryExpr{},
    %Ecto.Query.ByExpr{},
    %Ecto.Query.SelectExpr{},
    %Ecto.Query.LimitExpr{}
  ]

  test "update_all joins every join condition into its WHERE clause with AND" do
    query =
      from(c in Comment,
        join: u in User,
        on: u.id == c.author_id,
        join: p in Post,
        on: p.id == c.post_id,
        where: is_nil(c.text),
        update: [set: [lock_version: 2]]
      )

    assert query |> plan(:update_all) |> to_sql(:update_all) ==
             ~s|UPDATE "comments" AS c0 SET "lock_version" = 2 | <>
               ~s|FROM "users" AS u1, "posts" AS p2 | <>
               ~s|WHERE (u1."id" = c0."author_id") AND (p2."id" = c0."post_id") | <>
               ~s|AND ((c0."text" IS NULL))|
  end

  property "a join condition of a shape the adapter does not know is an error" do
    check all(
            operation <- member_of([:all, :update_all, :delete_all]),
            ids <- list_of(one_of([constant(nil), integer()]), min_length: 1, max_length: 4),
            position <- integer(0..(length(ids) - 1)),
            other_shape <- member_of(@other_shapes),
            max_runs: @law_runs
          ) do
      query = ids |> Enum.reduce(base_query(operation), &join_user/2) |> plan(operation)

      assert is_binary(to_sql(query, operation))

      assert_raise Ecto.QueryError, fn ->
        query |> reshape(position, other_shape) |> to_sql(operation)
      end
    end
  end

  defp base_query(:all), do: from(c in Comment, select: c.id)
  defp base_query(:update_all), do: from(c in Comment, update: [set: [lock_version: 2]])
  defp base_query(:delete_all), do: from(c in Comment)

  defp join_user(nil, query), do: join(query, :inner, [], u in User, on: true)
  defp join_user(id, query), do: join(query, :inner, [], u in User, on: u.id == ^id)

  defp reshape(query, position, shape) do
    reshape_on = &%{&1 | on: struct(shape, Map.from_struct(&1.on))}
    %{query | joins: List.update_at(query.joins, position, reshape_on)}
  end

  defp plan(query, operation) do
    {query, _, _} = Planner.plan(query, operation, XqliteEcto3)
    {query, _} = Planner.normalize(query, operation, XqliteEcto3, 0)
    query
  end

  defp to_sql(query, operation) do
    Connection |> apply(operation, [query]) |> IO.iodata_to_binary()
  end
end
