defmodule SelectoDBSQLite.TextSearchRankTenantTest do
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(db) end)

    sql(db, "CREATE VIRTUAL TABLE rank_notes USING fts5(tenant_id UNINDEXED, body)")

    sql(
      db,
      "INSERT INTO rank_notes(tenant_id, body) VALUES (7, 'secret plan'), (7, 'other words'), (7, 'more words')"
    )

    %{db: db}
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp domain(source) do
    %{
      name: "RankNotes",
      source:
        Map.merge(
          %{
            source_table: "rank_notes",
            primary_key: :rowid,
            fields: [:rowid, :tenant_id, :body],
            columns: %{
              rowid: %{type: :integer},
              tenant_id: %{type: :integer},
              body: %{type: :fts5}
            },
            associations: %{}
          },
          source
        ),
      schemas: %{},
      joins: %{}
    }
  end

  defp search(db, source, selected \\ ["rowid"]) do
    domain(source)
    |> Selecto.configure!(Selecto.Runtime.Context.new(Adapter, db), adapter: Adapter)
    |> Selecto.select(selected)
    |> Selecto.filter({"body", {:text_search, "secret"}})
  end

  defp ranked(query), do: Selecto.text_search_rank(query, ["body"], as: "rank")

  test "rows of another tenant change the rank, so a domain with a tenant field has none", %{
    db: db
  } do
    ranks = fn ->
      {:ok, {rows, _columns, _aliases}} =
        db |> search(%{}) |> Selecto.filter({"tenant_id", 7}) |> ranked() |> Selecto.execute()

      rows
    end

    before = ranks.()

    sql(
      db,
      "INSERT INTO rank_notes(tenant_id, body) VALUES (8, 'secret'), (8, 'secret'), (8, 'secret')"
    )

    refute ranks.() == before

    query = search(db, %{tenant_field: :tenant_id})

    for query <- [query, Selecto.with_tenant(query, 7)] do
      error = assert_raise Selecto.Error, fn -> ranked(query) end
      assert error.code == :unsupported_feature
      assert error.message =~ "counts the rows of every tenant"
    end

    assert {:ok, {[row], _columns, _aliases}} =
             query |> Selecto.with_tenant(7) |> Selecto.execute()

    assert Enum.to_list(row) == [1]
  end

  test "a table that states filters of its own has no rank", %{db: db} do
    # The query reads the columns of the table, and rowid is not among them.
    source = %{primary_key: :body, required_filters: [{"tenant_id", 7}]}
    query = search(db, source, ["body"])
    error = assert_raise Selecto.Error, fn -> query |> ranked() |> Selecto.to_sql() end
    assert error.code == :unsupported_feature
    assert error.message =~ "required filters"
    assert {:ok, {[row], _columns, _aliases}} = Selecto.execute(query)
    assert Enum.to_list(row) == ["secret plan"]
  end

  test "nor has a query with required filters of the domain or the host", %{db: db} do
    filter = {"tenant_id", 7}
    query = search(db, %{})
    limited = put_in(query.domain[:required_filters], [filter])

    for query <- [
          limited,
          Selecto.Tenant.require_tenant_filter(query, filter)
        ] do
      error = assert_raise Selecto.Error, fn -> ranked(query) end
      assert error.code == :unsupported_feature
      assert error.message =~ "required filters"
      assert {:ok, {[row], _columns, _aliases}} = Selecto.execute(query)
      assert Enum.to_list(row) == [1]
    end
  end
end
