defmodule SelectoDBSQLite.RequireFilterCallerTest do
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # `require_filter` asks for a filter from the caller. The tenant, the domain's required
  # filters and what the host adds limit the write, but do not count.
  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for sql <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, state TEXT, note TEXT)",
          "INSERT INTO orders VALUES (1,7,'open','a'),(2,7,'open','b'),(3,7,'done','c'),(4,8,'open','d')"
        ],
        do: {:ok, _} = Adapter.execute(db, sql, [], [])

    on_exit(fn -> Adapter.disconnect(db) end)
    %{db: db}
  end

  defp domain(extra, required? \\ true) do
    operation = %{
      enabled: true,
      bulk: true,
      require_filter: required?,
      expected_cardinality: :many
    }

    Map.merge(
      %{
        name: "Orders",
        source: %{
          source_table: "orders",
          primary_key: :id,
          tenant_field: :tenant_id,
          fields: [:id, :tenant_id, :state, :note],
          columns: %{
            id: %{type: :integer},
            tenant_id: %{type: :integer},
            state: %{type: :string},
            note: %{type: :string}
          },
          associations: %{}
        },
        schemas: %{},
        joins: %{},
        writes: %{
          operations: %{update: operation, delete: operation},
          fields: %{note: %{updatable: true}}
        }
      },
      extra
    )
  end

  defp engine(db, domain) do
    domain
    |> Selecto.configure!(Selecto.Runtime.Context.new(Adapter, db), adapter: Adapter)
    |> Selecto.with_tenant(7)
  end

  defp notes(db) do
    {:ok, %{rows: rows}} = Adapter.execute(db, "SELECT id, note FROM orders ORDER BY id", [], [])
    Enum.map_join(rows, ",", fn [id, note] -> "#{id}#{note}" end)
  end

  defp update(domain), do: domain |> SelectoUpdato.new() |> SelectoUpdato.update(%{note: "x"})
  defp delete(domain), do: domain |> SelectoUpdato.new() |> SelectoUpdato.delete()
  defp many(operation), do: SelectoUpdato.expected_cardinality(operation, :many)

  defp run(operation, engine, opts \\ []) do
    case operation |> many() |> SelectoUpdato.execute(engine, opts) do
      {:ok, _result} -> :ok
      {:error, error} -> error.type
    end
  end

  @required %{required_filters: [{"state", "open"}]}
  @before "1a,2b,3c,4d"

  test "a write without a filter of the caller changes nothing", %{db: db} do
    for extra <- [%{}, @required], build <- [&update/1, &delete/1] do
      domain = domain(extra)
      engine = engine(db, domain)
      host = Selecto.with_tenant(engine, %{tenant_id: 7, required_filters: [{"state", "open"}]})

      for {name, answer} <- [
            {"none", domain |> build.() |> run(engine)},
            {"empty", domain |> build.() |> SelectoUpdato.filter({:and, []}) |> run(engine)},
            {"host", domain |> build.() |> run(host)},
            {"context",
             domain
             |> build.()
             |> run(engine, context: %{required_filters: [{"state", "open"}]})},
            {"tenant",
             domain |> build.() |> SelectoUpdato.filter({"tenant_id", 7}) |> run(engine)}
          ] do
        assert {name, answer} == {name, :missing_predicate}
        assert {name, notes(db)} == {name, @before}
      end
    end
  end

  test "a filter of the command or of the query that guards it is one", %{db: db} do
    domain = domain(@required)
    engine = engine(db, domain)

    assert domain |> update() |> SelectoUpdato.filter({"id", 1}) |> run(engine) == :ok
    assert notes(db) == "1x,2b,3c,4d"

    guard = Selecto.filter(engine, {"id", 2})
    assert domain |> update() |> SelectoUpdato.enforce_query(guard) |> run(engine) == :ok
    assert notes(db) == "1x,2x,3c,4d"
  end

  test "without the flag the tenant is limit enough", %{db: db} do
    domain = domain(%{}, false)
    assert domain |> update() |> run(engine(db, domain)) == :ok
    assert notes(db) == "1x,2x,3x,4d"
  end
end
