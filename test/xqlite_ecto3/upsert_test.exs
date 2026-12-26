defmodule XqliteEcto3.UpsertTest do
  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  defmodule UU do
    use XqliteEcto3.TestSchemas.StandardUser, table: "upsert_users"
  end

  setup_all do
    create_table!(
      "upsert_users",
      user_columns(),
      ["CREATE UNIQUE INDEX IF NOT EXISTS upsert_users_email_index ON upsert_users(email)"]
    )
  end

  setup do
    clear_table!("upsert_users")
  end

  test "on_conflict: :nothing ignores duplicate" do
    {:ok, original} =
      Repo.insert(UU.changeset(%UU{}, %{name: "Alice", email: "a@b.com"}))

    {:ok, _} =
      Repo.insert(
        UU.changeset(%UU{}, %{name: "Alice2", email: "a@b.com"}),
        on_conflict: :nothing,
        conflict_target: [:email]
      )

    user = Repo.get(UU, original.id)
    assert user.name == "Alice"
  end

  test "on_conflict: :replace_all replaces all fields" do
    {:ok, _original} =
      Repo.insert(UU.changeset(%UU{}, %{name: "Bob", email: "b@b.com", age: 20}))

    {:ok, _} =
      Repo.insert(
        UU.changeset(%UU{}, %{name: "Bobby", email: "b@b.com", age: 30}),
        on_conflict: :replace_all,
        conflict_target: [:email]
      )

    user = Repo.get_by(UU, email: "b@b.com")
    assert user.name == "Bobby"
    assert user.age == 30
  end

  test "on_conflict with specific fields replaces only those" do
    {:ok, original} =
      Repo.insert(UU.changeset(%UU{}, %{name: "Carol", email: "c@b.com", age: 25}))

    {:ok, _} =
      Repo.insert(
        UU.changeset(%UU{}, %{name: "Carolina", email: "c@b.com", age: 99}),
        on_conflict: {:replace, [:name]},
        conflict_target: [:email]
      )

    user = Repo.get(UU, original.id)
    assert user.name == "Carolina"
    assert user.age == 25
  end

  test "on_conflict: :nothing with no conflict succeeds normally" do
    {:ok, user} =
      Repo.insert(
        UU.changeset(%UU{}, %{name: "Dave", email: "d@b.com"}),
        on_conflict: :nothing,
        conflict_target: [:email]
      )

    assert user.name == "Dave"
    assert Repo.get(UU, user.id).email == "d@b.com"
  end

  test "insert_all with on_conflict: :nothing" do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    {:ok, _} = Repo.insert(UU.changeset(%UU{}, %{name: "Eve", email: "e@b.com"}))

    {count, nil} =
      Repo.insert_all(
        UU,
        [
          %{name: "Eve2", email: "e@b.com", inserted_at: now, updated_at: now},
          %{name: "Fay", email: "f@b.com", inserted_at: now, updated_at: now}
        ],
        on_conflict: :nothing,
        conflict_target: [:email]
      )

    assert count == 1

    assert Repo.all(from(u in UU, select: u.name, order_by: u.name)) == ["Eve", "Fay"]
  end

  test "insert_all from a query source with on_conflict upserts" do
    {:ok, _} = Repo.insert(UU.changeset(%UU{}, %{name: "Gus", email: "g@b.com", age: 30}))

    source =
      from(u in UU,
        where: u.email == "g@b.com",
        select: %{
          name: u.name,
          email: u.email,
          age: u.age + 1,
          inserted_at: u.inserted_at,
          updated_at: u.updated_at
        }
      )

    assert {1, nil} =
             Repo.insert_all(UU, source,
               on_conflict: {:replace, [:age]},
               conflict_target: [:email]
             )

    assert Repo.get_by(UU, email: "g@b.com").age == 31
  end

  @replace_age [on_conflict: {:replace, [:age]}, conflict_target: [:email]]

  test "insert_all from a union_all source with on_conflict upserts" do
    seed_ages(["h@b.com"])
    source = union_all(aged("", false), ^aged("new-", false))

    assert {2, nil} = Repo.insert_all("ages", source, @replace_age)
    assert stored_ages() == %{"h@b.com" => 31, "new-h@b.com" => 31}
  end

  property "insert_all with on_conflict writes the rows its combined source selects" do
    seed_ages(["i@b.com", "j@b.com"])

    check all(
            kinds <- list_of(member_of([:union, :union_all, :except, :intersect]), length: 1..3),
            filtered <- list_of(boolean(), length: 4),
            ordered <- boolean(),
            max_runs: 2000
          ) do
      source = combined(kinds, filtered, ordered)
      selected = Map.new(Repo.all(source), &{&1.email, &1.age})
      expected = Map.merge(stored_ages(), selected)

      {:error, written} =
        Repo.transaction(fn ->
          Repo.insert_all("ages", source, @replace_age)
          Repo.rollback(stored_ages())
        end)

      assert written == expected
    end
  end

  defp combined(kinds, [first | rest], ordered) do
    source =
      [kinds, rest, ["", "new-", ""]]
      |> Enum.zip()
      |> Enum.reduce(aged("", first), fn {kind, filtered, prefix}, query ->
        %{query | combinations: query.combinations ++ [{kind, aged(prefix, filtered)}]}
      end)

    if ordered, do: order_by(source, fragment("2")), else: source
  end

  defp aged(prefix, filtered) do
    query =
      from(a in "ages", select: %{email: fragment("? || ?", ^prefix, a.email), age: a.age + 1})

    if filtered, do: where(query, [a], a.email != "j@b.com"), else: query
  end

  defp seed_ages(emails) do
    Repo.query!("CREATE TABLE ages (email TEXT UNIQUE, age INTEGER)")
    Repo.insert_all("ages", for(email <- emails, do: %{email: email, age: 30}))
  end

  defp stored_ages, do: Map.new(Repo.all(from(a in "ages", select: {a.email, a.age})))
end
