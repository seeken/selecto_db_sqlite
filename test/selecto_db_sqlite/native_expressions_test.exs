defmodule SelectoDBSQLite.NativeExpressionsTest do
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE sales (id INTEGER PRIMARY KEY, doc TEXT)",
          "INSERT INTO sales VALUES (1, '{}')"
        ],
        do: {:ok, _result} = Adapter.execute(connection, sql, [], [])

    domain = %{
      name: "Sales",
      source: %{
        source_table: "sales",
        primary_key: :id,
        fields: [:id, :doc],
        redact_fields: [],
        columns: %{id: %{type: :integer}, doc: %{type: :json}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    %{connection: connection, sales: Selecto.configure!(domain, connection, adapter: Adapter)}
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  test "a decimal can be selected as a literal", context do
    for literal <- [Decimal.new("1.50"), Expr.lit(Decimal.new("1.50"))] do
      query = context.sales |> Selecto.select([literal]) |> Selecto.filter({"id", 1})
      assert rows(query) == [[1.5]]
    end
  end

  test "a literal keeps its type in computed values", context do
    text = {:literal, "00701"}

    expressions = [
      Expr.cast(text, :string),
      Expr.cast(Expr.coalesce([Expr.nullif(text, text), text]), :string),
      Expr.cast(Expr.nullif(text, {:literal, "701"}), :string),
      Expr.cast(text, :integer),
      Expr.cast(Expr.nullif({:literal, Decimal.new("1.50")}, {:literal, 2.5}), :decimal),
      Expr.cast({:literal, "2026-03-08"}, :date)
    ]

    query = context.sales |> Selecto.select(expressions) |> Selecto.filter({"id", 1})

    assert [["00701", "00701", "00701", 701, decimal, date]] = rows(query)
    assert decimal == 1.5
    assert to_string(date) == "2026-03-08"
  end
end
