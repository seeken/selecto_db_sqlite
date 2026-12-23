defmodule SelectoDBSQLite.LoneProjectionTest do
  @moduledoc "Array, JSON and window columns can be all that a query selects."
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE makers (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE docs (id INTEGER PRIMARY KEY, name TEXT, meta TEXT, maker_id INTEGER)",
          "INSERT INTO makers VALUES (1, 'm')",
          ~s|INSERT INTO docs VALUES (1, 'a', '{"n":1}', 1), (2, 'b', '{"n":2}', 1)|
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{docs: Selecto.configure!(domain(), connection, adapter: Adapter)}
  end

  test "array operations", %{docs: docs} do
    one = Selecto.array_select(docs, {:array_agg, "name", as: "names"})
    assert [[names]] = rows(one)
    assert Jason.decode!(names) == ["a", "b"]

    two =
      Selecto.array_select(docs, [
        {:array_agg, "name", as: "names"},
        {:array_agg, "maker.name", as: "makers"}
      ])

    assert [[names, makers]] = rows(two)
    assert {Jason.decode!(names), Jason.decode!(makers)} == {["a", "b"], ["m", "m"]}
  end

  test "JSON operations", %{docs: docs} do
    query =
      Selecto.json_select(docs, [
        {:json_extract, "meta", "$.n", as: "n"},
        {:json_extract, "meta", "$.n", as: "again"}
      ])

    assert rows(query) == [[1, 1], [2, 2]]
  end

  test "a window function", %{docs: docs} do
    query =
      Selecto.window_function(docs, :row_number, [], over: [order_by: ["id"]], as: "place")

    assert rows(query) == [[1], [2]]
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp domain do
    %{
      name: "Docs",
      source: %{
        source_table: "docs",
        primary_key: :id,
        fields: [:id, :name, :meta, :maker_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          meta: %{type: :json},
          maker_id: %{type: :integer}
        },
        associations: %{
          maker: %{queryable: :makers, field: :maker, owner_key: :maker_id, related_key: :id}
        }
      },
      schemas: %{
        makers: %{
          source_table: "makers",
          primary_key: :id,
          fields: [:id, :name],
          redact_fields: [],
          columns: %{id: %{type: :integer}, name: %{type: :string}},
          associations: %{}
        }
      },
      joins: %{maker: %{type: :left}}
    }
  end
end
