defmodule SelectoDBSQLite.UpsertSiblingsTest do
  @moduledoc """
  Two entries of one nested write that reach the same row. Each keeps the rule beside the
  stored row, both together break it.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    sql(db, "CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER)")

    sql(db, """
    CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, code TEXT UNIQUE,
      amount INTEGER, room INTEGER)
    """)

    sql(db, "INSERT INTO orders VALUES (1, 5)")
    sql(db, "INSERT INTO lines VALUES (2, 1, 'a', 5, 7)")
    %{db: db}
  end

  for {name, entries} <- [
        {"two upserts of a stored row",
         %{"upsert" => [%{id: 9, code: "a", amount: 6}, %{id: 10, code: "a", room: 6}]}},
        {"two upserts of a new row",
         %{"upsert" => [%{id: 9, code: "n", amount: 6, room: 7}, %{id: 10, code: "n", room: 6}]}},
        {"an upsert and an update",
         %{"upsert" => [%{id: 9, code: "a", amount: 6}], "update" => [%{id: 2, room: 6}]}},
        {"an insert and an upsert",
         %{
           "create" => [%{id: 9, code: "n", amount: 6, room: 7}],
           "upsert" => [%{id: 10, code: "n", room: 6}]
         }}
      ] do
    @tag entries: entries
    test "#{name}: refused, and nothing is written", %{db: db, entries: entries} do
      assert {:error, _} = write(db, entries)
      assert [[5]] = sql(db, "SELECT amount FROM orders")
      assert [[2, 5, 7]] = sql(db, "SELECT id, amount, room FROM lines")
    end
  end

  test "one upsert of the stored row is written", %{db: db} do
    assert {:ok, _} = write(db, %{"upsert" => [%{id: 9, code: "a", amount: 6}]})
    assert [[2, 6, 7]] = sql(db, "SELECT id, amount, room FROM lines")
  end

  defp write(db, entries) do
    domain = domain()

    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{amount: 1, lines: Map.put(entries, "mode", "delta")})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(Selecto.configure!(domain, db, adapter: Adapter))
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp domain do
    lines =
      table("lines",
        id: :integer,
        order_id: :integer,
        code: :string,
        amount: :integer,
        room: :integer
      )
      |> Map.put(:rules, %{
        schema: "selecto.data_rules.v1",
        normalizers: %{},
        definitions: %{
          fits: %{
            version: 1,
            test: %{op: "value.compare_path", path: ["room"], comparison: "lt"}
          }
        },
        bindings: %{
          fits: %{
            subject: %{scope: "candidate", path: ["amount"]},
            operations: ["insert", "update"],
            rule: %{id: :fits, version: 1}
          }
        }
      })

    put_in(table("orders", id: :integer, amount: :integer), [:writes, :relationships], %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update, :delete, :upsert],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        strategy: :sync,
        identity_fields: [:id],
        write: %{modes: [:delta], create: true, update: true, delete: true}
      }
    })
  end

  defp table(name, columns) do
    %{
      name: name,
      source: %{
        source_table: name,
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[if(columns[:code], do: :code, else: :id)]]}
        },
        fields:
          Map.new(columns, fn {field, _type} ->
            {field, %{insertable: true, updatable: field in [:amount, :room]}}
          end)
      }
    }
  end
end
