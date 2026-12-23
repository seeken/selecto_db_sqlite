defmodule SelectoDBSQLite.NestedJsonTest do
  @moduledoc """
  JSON inside a JSON document is a value of that document, not a string that
  holds more JSON.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, person_id INTEGER, product TEXT, tags TEXT)",
          "CREATE TABLE items (id INTEGER PRIMARY KEY, order_id INTEGER, sku TEXT, info TEXT)",
          "INSERT INTO people VALUES (1, 'Ann'), (2, 'Ben')",
          ~s|INSERT INTO orders VALUES (1, 1, 'Desk', '["new",1]'), (2, 1, '[1]', 'not JSON'), (3, 1, 'Lamp', NULL)|,
          ~s|INSERT INTO items VALUES (1, 1, 'A', '{"size":[1,2]}'), (2, 1, 'B', '7')|
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  test "lists in lists, with and without an order and a limit", %{connection: connection} do
    items = [%{"sku" => "A", "info" => %{"size" => [1, 2]}}, %{"sku" => "B", "info" => 7}]

    for {options, items} <- [
          {%{}, items},
          {%{order_by: [{:asc, :id}]}, items},
          {%{order_by: [{:asc, :id}], limit: 1}, Enum.take(items, 1)}
        ],
        {sku, info} <- [{"sku", "info"}, {:sku, :info}] do
      nested =
        Map.merge(options, %{
          key: "items",
          fields: [sku, info],
          target_schema: :items,
          format: :json_agg,
          join_path: [:orders, :items]
        })

      assert collected(connection, %{fields: ["product", "tags"], nested: [nested]}) == [
               %{"product" => "Desk", "tags" => ["new", 1], "items" => items},
               %{"product" => "[1]", "tags" => "not JSON", "items" => []},
               %{"product" => "Lamp", "tags" => nil, "items" => []}
             ]

      assert [%{"items" => [%{"size" => [1, 2]} | _rest]}, %{"items" => []}, _lamp] =
               collected(connection, %{
                 fields: ["product"],
                 nested: [%{nested | fields: [info]}]
               })
    end
  end

  test "a stored JSON column by itself", %{connection: connection} do
    tags = [["new", 1], "not JSON", nil]

    for format <- [:json_agg, :array_agg],
        do: assert(collected(connection, %{fields: ["tags"], format: format}) == tags)

    orders =
      Selecto.configure!(%{domain() | source: orders(), joins: %{}}, connection, adapter: Adapter)

    assert {:ok, {[[json]], _columns, _aliases}} =
             orders |> Selecto.json_select({:json_agg, "tags", as: "tags"}) |> Selecto.execute()

    assert Jason.decode!(json) == tags
  end

  defp collected(connection, collection) do
    query =
      domain()
      |> Selecto.configure!(connection, adapter: Adapter)
      |> Selecto.select(["name"])
      |> Selecto.subselect([
        Map.merge(
          %{target_schema: :orders, format: :json_agg, alias: "orders", join_path: [:orders]},
          collection
        )
      ])
      |> Selecto.order_by("name")

    assert {:ok, {[["Ann", json], ["Ben", "[]"]], _columns, _aliases}} = Selecto.execute(query)
    Jason.decode!(json)
  end

  defp domain do
    %{
      name: "People",
      source:
        source("people", [id: :integer, name: :string], %{
          orders: association(:orders, :person_id)
        }),
      schemas: %{
        orders: orders(),
        items: source("items", [id: :integer, order_id: :integer, sku: :string, info: :json], %{})
      },
      joins: %{orders: %{type: :left, name: "orders"}}
    }
  end

  defp orders do
    source(
      "orders",
      [id: :integer, person_id: :integer, product: :string, tags: :jsonb],
      %{items: association(:items, :order_id)}
    )
  end

  defp association(name, key),
    do: %{field: name, queryable: name, owner_key: :id, related_key: key}

  defp source(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: associations
    }
  end
end
