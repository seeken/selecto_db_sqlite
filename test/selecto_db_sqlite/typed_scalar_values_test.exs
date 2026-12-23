defmodule SelectoDBSQLite.TypedScalarValuesTest do
  @moduledoc """
  A value that is none of its column's type is refused before a statement, and a map or
  list of a JSON or array column is stored as JSON.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @columns [
    count: {:integer, "INTEGER"},
    ratio: {:float, "REAL"},
    amount: {:decimal, "NUMERIC"},
    active: {:boolean, "INTEGER"},
    key: {:uuid, "TEXT"},
    note: {:string, "TEXT"},
    doc: {:json, "TEXT"},
    docb: {:jsonb, "TEXT"},
    data: {:map, "TEXT"},
    tags: {{:array, :string}, "TEXT"},
    sizes: {{:array, :integer}, "TEXT"}
  ]

  @today ~D[2026-01-12]

  @invalid [
    count: ["x", "", "1.5", 1.5, Decimal.new("1.5"), :one, @today, ["x"]],
    ratio: ["x", "", "true", :one, @today],
    amount: ["x", :one, @today],
    active: ["x", "true", "", 2, 0.5, :yes, @today],
    key: [1, true, :one, @today],
    doc: [{1, 2}, %{"a" => {1, 2}}, [<<255>>], <<255>>],
    tags: ["x", 1, true],
    sizes: [["x"], [[1], ["x"]]]
  ]

  @valid [
    count: [{1, 1}, {"12", 12}, {2.0, 2}, {Decimal.new(3), 3}],
    ratio: [{1, 1.0}, {"1.5", 1.5}, {Decimal.new("2.5"), 2.5}],
    amount: [{1, 1}, {"1.5", 1.5}, {Decimal.new("2.5"), 2.5}],
    active: [{true, 1}, {false, 0}, {1, 1}, {"0", 0}],
    note: [{"x", "x"}, {12, "12"}, {@today, "2026-01-12"}],
    doc: [
      {"x", ~s("x")},
      {~s({"a":1}), ~S("{\"a\":1}")},
      {12, "12"},
      {~D[2026-01-12], ~s("2026-01-12")},
      {nil, nil}
    ],
    tags: [{~s(["a"]), ~s(["a"])}, {nil, nil}]
  ]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    columns = Enum.map_join(@columns, ", ", fn {name, {_type, sql}} -> "#{name} #{sql}" end)

    {:ok, _} =
      Adapter.execute(
        connection,
        "CREATE TABLE items (id INTEGER PRIMARY KEY, #{columns})",
        [],
        []
      )

    %{engine: Selecto.configure!(domain(), connection, adapter: Adapter), connection: connection}
  end

  test "a value of another type is refused", context do
    for {field, values} <- @invalid, value <- values, write <- [:insert, :update, :upsert] do
      assert {field, value, write, {:error, %{type: :invalid_value}}} =
               {field, value, write, write(context, write, field, value)}

      assert stored(context, field) in [[], [[nil]]]
    end
  end

  test "a value of the type is stored", context do
    for {field, values} <- @valid,
        {value, stored} <- values,
        write <- [:insert, :update, :upsert] do
      assert {field, value, write, {:ok, _result}} =
               {field, value, write, write(context, write, field, value)}

      assert {field, value, stored(context, field)} == {field, value, [[stored]]}
    end
  end

  test "maps and lists are stored as JSON", context do
    for {field, value} <- [
          doc: %{"a" => [1, nil, "x"]},
          doc: ["x"],
          doc: [1],
          doc: [],
          doc: %{},
          doc: true,
          docb: %{"a" => %{"b" => 1.5}},
          data: %{"a" => false},
          tags: ["x"],
          tags: [["a", "b"], ["c", nil]],
          tags: [],
          sizes: [1, 2]
        ],
        write <- [:insert, :update, :upsert] do
      assert {field, value, write, {:ok, _result}} =
               {field, value, write, write(context, write, field, value)}

      assert [[json]] = stored(context, field)
      assert {field, Jason.decode!(json)} == {field, value}
    end
  end

  test "a stored document can be read by path", context do
    assert {:ok, _result} = write(context, :insert, :doc, %{"zone" => %{"name" => "north"}})

    assert {:ok, {[["north"]], _columns, _aliases}} =
             context.engine
             |> Selecto.select(["doc.zone.name"])
             |> Selecto.filter({"doc.zone.name", "north"})
             |> Selecto.execute()
  end

  defp stored(%{connection: connection}, field) do
    {:ok, %{rows: rows}} =
      Adapter.execute(connection, "SELECT #{field} FROM items WHERE id = 7", [], [])

    rows
  end

  defp write(%{engine: engine, connection: connection}, write, field, value) do
    {:ok, _} = Adapter.execute(connection, "DELETE FROM items", [], [])

    if write != :insert,
      do: {:ok, _} = Adapter.execute(connection, "INSERT INTO items (id) VALUES (7)", [], [])

    values = %{to_string(field) => value}
    row = Map.put(values, "id", 7)
    new = Selecto.write(engine)

    case write do
      :insert -> SelectoUpdato.insert(new, row)
      :update -> new |> SelectoUpdato.update(values) |> SelectoUpdato.filter({"id", 7})
      :upsert -> new |> SelectoUpdato.upsert(row) |> SelectoUpdato.conflict_target(["id"])
    end
    |> SelectoUpdato.execute(engine)
  end

  defp domain do
    columns = Map.new(@columns, fn {name, {type, _sql}} -> {name, %{type: type}} end)
    columns = Map.put(columns, :id, %{type: :integer})

    %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [["id"]]}
        },
        fields:
          Map.new(columns, fn {name, _column} ->
            {name, %{insertable: true, updatable: name != :id}}
          end)
      }
    }
  end
end
