defmodule XqliteEcto3.QueryFeaturesTest do
  use XqliteEcto3.AdapterCase, async: true
  use ExUnitProperties

  defmodule QU do
    use Ecto.Schema

    import Ecto.Changeset

    schema "qf_users" do
      field(:name, :string)
      field(:email, :string)
      field(:age, :integer)
      field(:active, :boolean, default: true)
      timestamps()
    end

    def changeset(user, attrs \\ %{}),
      do: user |> cast(attrs, [:name, :email, :age, :active]) |> validate_required([:name])
  end

  defmodule QP do
    use Ecto.Schema

    import Ecto.Changeset

    schema "qf_posts" do
      field(:title, :string)
      field(:body, :string)
      belongs_to(:user, XqliteEcto3.QueryFeaturesTest.QU)
      timestamps()
    end

    def changeset(post, attrs \\ %{}),
      do: post |> cast(attrs, [:title, :body, :user_id]) |> validate_required([:title])
  end

  defmodule QA do
    use Ecto.Schema

    @primary_key false
    schema "qf_amounts" do
      field(:g, :integer)
      field(:amount, :decimal)
    end
  end

  setup_all do
    create_table!("qf_users", user_columns())
    create_table!("qf_posts", post_columns("qf_users"))
    create_table!("qf_amounts", "g INTEGER, amount DECIMAL")
  end

  setup do
    clear_tables!(["qf_posts", "qf_users"])

    {:ok, u1} = Repo.insert(QU.changeset(%QU{}, %{name: "Alice", age: 30, email: "a@b.com"}))
    {:ok, u2} = Repo.insert(QU.changeset(%QU{}, %{name: "Bob", age: 25, email: "b@b.com"}))
    {:ok, u3} = Repo.insert(QU.changeset(%QU{}, %{name: "Carol", age: 35}))

    {:ok, _} = Repo.insert(QP.changeset(%QP{}, %{title: "Alice post", user_id: u1.id}))
    {:ok, _} = Repo.insert(QP.changeset(%QP{}, %{title: "Bob post 1", user_id: u2.id}))
    {:ok, _} = Repo.insert(QP.changeset(%QP{}, %{title: "Bob post 2", user_id: u2.id}))

    {:ok, alice: u1, bob: u2, carol: u3}
  end

  # ---------------------------------------------------------------------------
  # where variants
  # ---------------------------------------------------------------------------

  test "where with equality" do
    users = Repo.all(from(u in QU, where: u.name == "Alice"))
    assert [%{name: "Alice"}] = users
  end

  test "where with inequality" do
    users = Repo.all(from(u in QU, where: u.name != "Alice", order_by: u.name))
    names = Enum.map(users, & &1.name)
    assert names == ["Bob", "Carol"]
  end

  test "where with in" do
    users = Repo.all(from(u in QU, where: u.name in ["Alice", "Carol"], order_by: u.name))
    names = Enum.map(users, & &1.name)
    assert names == ["Alice", "Carol"]
  end

  test "where with is_nil" do
    users = Repo.all(from(u in QU, where: is_nil(u.email)))
    assert [%{name: "Carol"}] = users
  end

  test "where with not" do
    users = Repo.all(from(u in QU, where: not is_nil(u.email), order_by: u.name))
    names = Enum.map(users, & &1.name)
    assert names == ["Alice", "Bob"]
  end

  test "where with like" do
    users = Repo.all(from(u in QU, where: like(u.name, "A%")))
    assert [%{name: "Alice"}] = users
  end

  test "where with pinned variable" do
    name = "Bob"
    users = Repo.all(from(u in QU, where: u.name == ^name))
    assert [%{name: "Bob"}] = users
  end

  test "where with and composition" do
    users = Repo.all(from(u in QU, where: u.age > 20 and u.age < 35))
    assert [%{name: "Alice"}, %{name: "Bob"}] = Enum.sort_by(users, & &1.name)
  end

  test "where with or composition" do
    users = Repo.all(from(u in QU, where: u.age == 25 or u.age == 35, order_by: u.age))
    names = Enum.map(users, & &1.name)
    assert names == ["Bob", "Carol"]
  end

  # ---------------------------------------------------------------------------
  # order_by
  # ---------------------------------------------------------------------------

  test "order_by descending" do
    names = Repo.all(from(u in QU, select: u.name, order_by: [desc: u.name]))
    assert names == ["Carol", "Bob", "Alice"]
  end

  test "order_by multiple fields" do
    names = Repo.all(from(u in QU, select: u.name, order_by: [asc: u.active, asc: u.name]))
    assert names == ["Alice", "Bob", "Carol"]
  end

  # ---------------------------------------------------------------------------
  # offset and pagination
  # ---------------------------------------------------------------------------

  test "limit with offset" do
    names = Repo.all(from(u in QU, select: u.name, order_by: u.name, limit: 2, offset: 1))
    assert names == ["Bob", "Carol"]
  end

  test "offset without limit" do
    names = Repo.all(from(u in QU, select: u.name, order_by: u.name, offset: 2))
    assert names == ["Carol"]
  end

  # ---------------------------------------------------------------------------
  # select variations
  # ---------------------------------------------------------------------------

  test "select multiple fields as tuple" do
    results = Repo.all(from(u in QU, select: {u.name, u.age}, order_by: u.name))
    assert results == [{"Alice", 30}, {"Bob", 25}, {"Carol", 35}]
  end

  test "select with map syntax" do
    results = Repo.all(from(u in QU, select: %{n: u.name, a: u.age}, order_by: u.name))
    assert results == [%{n: "Alice", a: 30}, %{n: "Bob", a: 25}, %{n: "Carol", a: 35}]
  end

  test "select with expression" do
    results = Repo.all(from(u in QU, select: u.age + 1, order_by: u.age))
    assert results == [26, 31, 36]
  end

  # ---------------------------------------------------------------------------
  # distinct
  # ---------------------------------------------------------------------------

  test "distinct true" do
    active_values = Repo.all(from(u in QU, select: u.active, distinct: true))
    assert active_values == [true]
  end

  # ---------------------------------------------------------------------------
  # group_by and having
  # ---------------------------------------------------------------------------

  test "group_by with count" do
    results =
      Repo.all(
        from(p in QP,
          group_by: p.user_id,
          select: {p.user_id, count(p.id)},
          order_by: [desc: count(p.id)]
        )
      )

    [{bob_id, 2}, {alice_id, 1}] = results
    assert is_integer(bob_id)
    assert is_integer(alice_id)
  end

  test "having filters groups" do
    results =
      Repo.all(
        from(p in QP,
          group_by: p.user_id,
          having: count(p.id) > 1,
          select: p.user_id
        )
      )

    assert [_bob_id] = results
  end

  # ---------------------------------------------------------------------------
  # subqueries
  # ---------------------------------------------------------------------------

  test "subquery in where with in" do
    active_user_ids = from(u in QU, where: u.age > 28, select: u.id)

    posts =
      Repo.all(from(p in QP, where: p.user_id in subquery(active_user_ids), select: p.title))

    assert "Alice post" in posts
  end

  # ---------------------------------------------------------------------------
  # fragments
  # ---------------------------------------------------------------------------

  test "fragment in select" do
    results =
      Repo.all(
        from(u in QU,
          select: fragment("upper(?)", u.name),
          order_by: u.name
        )
      )

    assert results == ["ALICE", "BOB", "CAROL"]
  end

  test "fragment in where" do
    users =
      Repo.all(
        from(u in QU,
          where: fragment("length(?)", u.name) > 4,
          select: u.name
        )
      )

    assert "Alice" in users
    assert "Carol" in users
    refute "Bob" in users
  end

  test "a fragment source that names its columns in another order raises" do
    query = from(f in fragment("SELECT 1 AS a, 2 AS b", columns: [:b, :a]), select: f.a)

    assert_raise Ecto.QueryError, fn -> Repo.all(query) end
  end

  property "a fragment source with a columns: list raises, wherever it stands" do
    check all(
            names <- shuffle([:id, :name, :age]),
            count <- integer(1..3),
            place <- member_of([:from, :schema, :join, :cte]),
            max_runs: 2000
          ) do
      query = names |> Enum.take(count) |> renaming(place)
      assert_raise Ecto.QueryError, fn -> Repo.all(query) end
    end
  end

  test "field/2 takes the column's name as a string", %{alice: alice, bob: bob} do
    named = from(u in QU, where: field(u, ^"name") == "Bob", select: field(u, ^"name"))
    assert Repo.all(named) == ["Bob"]

    posts = from(p in QP, where: p.user_id == field(parent_as(:u), ^"id"), select: 1)
    authors = from(u in QU, as: :u, where: exists(posts), order_by: u.id, select: u.id)
    assert Repo.all(authors) == [alice.id, bob.id]
  end

  # ---------------------------------------------------------------------------
  # exists?
  # ---------------------------------------------------------------------------

  test "Repo.exists? returns true when matching" do
    assert Repo.exists?(from(u in QU, where: u.name == "Alice"))
  end

  test "Repo.exists? returns false when not matching" do
    refute Repo.exists?(from(u in QU, where: u.name == "Nobody"))
  end

  # ---------------------------------------------------------------------------
  # Repo.one / Repo.one!
  # ---------------------------------------------------------------------------

  test "Repo.one returns single result" do
    user = Repo.one(from(u in QU, where: u.name == "Alice"))
    assert user.name == "Alice"
  end

  test "Repo.one returns nil for no results" do
    assert Repo.one(from(u in QU, where: u.name == "Nobody")) == nil
  end

  test "Repo.one! raises for no results" do
    assert_raise Ecto.NoResultsError, fn ->
      Repo.one!(from(u in QU, where: u.name == "Nobody"))
    end
  end

  # ---------------------------------------------------------------------------
  # Repo.get!
  # ---------------------------------------------------------------------------

  test "Repo.get! raises for missing id" do
    assert_raise Ecto.NoResultsError, fn ->
      Repo.get!(QU, 999_999)
    end
  end

  # ---------------------------------------------------------------------------
  # Empty result set
  # ---------------------------------------------------------------------------

  test "all on empty result returns empty list" do
    Repo.delete_all(QP)
    Repo.delete_all(QU)

    assert Repo.all(QU) == []
  end

  # ---------------------------------------------------------------------------
  # Inline string-literal escaping
  # ---------------------------------------------------------------------------

  test "literal comparison with a backslash matches the stored value" do
    {:ok, _} = Repo.insert(QU.changeset(%QU{}, %{name: "back\\slash"}))

    # The RHS is a query literal inlined into the SQL. SQLite treats
    # backslash as an ordinary character, so the emitted literal must not
    # double it — otherwise the comparison silently matches nothing.
    names = Repo.all(from(u in QU, where: u.name == "back\\slash", select: u.name))
    assert names == ["back\\slash"]
  end

  # ---------------------------------------------------------------------------
  # Decimal parameters in comparisons
  # ---------------------------------------------------------------------------

  # SQLite only coerces a comparison's two sides when one of them is a column
  # whose affinity says how; against an aggregate, an arithmetic expression or
  # a `coalesce` it compares by storage class, where every number sorts below
  # every text. Each comparison below therefore runs twice, once with a
  # decimal parameter and once with the equivalent float, and the two must
  # agree. Group 1 sums to 10.5 and group 2 to 50.5, both above 10.
  describe "decimal parameters in comparisons" do
    setup do
      clear_table!("qf_amounts")

      Repo.insert_all(QA, [
        %{g: 1, amount: Decimal.new("5")},
        %{g: 1, amount: Decimal.new("5.5")},
        %{g: 2, amount: Decimal.new("50")},
        %{g: 2, amount: Decimal.new("0.5")}
      ])

      :ok
    end

    test "a column comparison keeps the rows above the parameter" do
      assert amounts_above(Decimal.new("10")) == ["50"]
      assert amounts_above(10.0) == ["50"]
    end

    test "an aggregate comparison in HAVING sees both groups" do
      assert groups_summing_above(Decimal.new("10")) == [1, 2]
      assert groups_summing_above(10.0) == [1, 2]
    end

    test "the reverse direction excludes both groups" do
      below = fn param ->
        from(a in QA, group_by: a.g, having: sum(a.amount) < ^param, select: a.g)
        |> Repo.all()
        |> Enum.sort()
      end

      assert below.(Decimal.new("1")) == []
      assert below.(1.0) == []
    end

    test "an arithmetic expression compares by value" do
      above = fn param ->
        from(a in QA, where: fragment("? + 0", a.amount) > ^param, select: a.amount)
        |> Repo.all()
        |> Enum.map(&Decimal.to_string(&1, :normal))
      end

      assert above.(Decimal.new("10")) == ["50"]
      assert above.(10.0) == ["50"]
    end

    test "a coalesced column compares by value" do
      above = fn param ->
        from(a in QA, where: coalesce(a.amount, 0) > ^param, select: a.amount)
        |> Repo.all()
        |> Enum.map(&Decimal.to_string(&1, :normal))
      end

      assert above.(Decimal.new("10")) == ["50"]
      assert above.(10.0) == ["50"]
    end

    # A decimal that lands in expression position is written into the SQL as
    # a numeric literal instead of being bound, so it has to clear the same
    # precision guard — otherwise it is a second way into the silent
    # rounding the guard exists to refuse. There is no parameter position to
    # report for an inlined value.
    test "an inlined decimal beyond float64's exact precision is refused" do
      beyond = Decimal.new("12345678901234567890.12345")

      err =
        assert_raise XqliteEcto3.DecimalPrecisionError, fn ->
          Ecto.Adapters.SQL.to_sql(:all, Repo, inline_decimal_query(beyond))
        end

      assert Decimal.equal?(err.value, beyond)
      assert err.index == nil
      assert err.reason == :precision
    end

    test "an inlined decimal within range is written as a numeric literal" do
      {sql, []} = Ecto.Adapters.SQL.to_sql(:all, Repo, inline_decimal_query(Decimal.new("19.99")))

      assert sql =~ "19.99"
    end

    # The number ten written as 10^7000 * 10^-6999: within float64's range, so
    # it is inlined, and 7002 characters long once written out. SQLite reads
    # the literal as the number it is.
    test "an inlined decimal with a wide written-out form is a literal SQLite reads" do
      ten = Decimal.new(1, Integer.pow(10, 7000), -6999)

      {sql, []} = Ecto.Adapters.SQL.to_sql(:all, Repo, inline_decimal_query(ten))

      assert sql =~ "10."
      assert [%QA{amount: amount}] = Repo.all(inline_decimal_query(ten))
      assert Decimal.equal?(amount, Decimal.new("50"))
    end

    # A zero is representable at every exponent, and 0E-100000 written out is
    # 100002 characters, so the literal is the digit rather than the form.
    test "an inlined zero is written as one digit whatever its exponent" do
      zero = Decimal.new(1, 0, -100_000)

      {sql, []} = Ecto.Adapters.SQL.to_sql(:all, Repo, inline_decimal_query(zero))

      assert sql =~ "> 0"
      assert length(Repo.all(inline_decimal_query(zero))) == 4
    end

    test "a whole number past float64's exact range compares digit for digit" do
      big = Decimal.new("9223372036854775806")
      Repo.insert_all(QA, [%{g: 3, amount: big}])

      loaded =
        from(a in QA, where: a.g == 3 and a.amount == ^big, select: a.amount) |> Repo.all()

      assert [stored] = loaded
      assert Decimal.equal?(stored, big)
    end
  end

  defp renaming(names, :cte), do: with_cte(QU, "c", as: fragment("SELECT 1", columns: ^names))
  defp renaming(names, :from), do: from(fragment("SELECT 1", columns: ^names), select: 1)
  defp renaming(names, :join), do: join(QU, :cross, [], fragment("SELECT 1", columns: ^names))
  defp renaming(names, :schema), do: from({fragment("SELECT 1", columns: ^names), QU}, select: 1)

  # Ecto's own builders always pin a decimal into the parameter list, so the
  # struct only reaches expression position in a query assembled by hand.
  defp inline_decimal_query(decimal) do
    %Ecto.Query{
      from: %Ecto.Query.FromExpr{source: {"qf_amounts", QA}},
      wheres: [
        %Ecto.Query.BooleanExpr{
          expr: {:>, [], [{{:., [], [{:&, [], [0]}, :amount]}, [], []}, decimal]},
          op: :and,
          params: []
        }
      ]
    }
  end

  defp amounts_above(param) do
    from(a in QA, where: a.amount > ^param, select: a.amount)
    |> Repo.all()
    |> Enum.map(&Decimal.to_string(&1, :normal))
    |> Enum.sort()
  end

  defp groups_summing_above(param) do
    from(a in QA, group_by: a.g, having: sum(a.amount) > ^param, select: a.g)
    |> Repo.all()
    |> Enum.sort()
  end
end
