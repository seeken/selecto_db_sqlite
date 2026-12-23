defmodule SelectoDBSQLite.EngineDomainLimitTest do
  @moduledoc """
  A write keeps the filters that the domain of its engine requires, also when it
  was built from a domain of the same table without them.

  Item 1 is tenant 10's and item 2 is tenant 20's.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter
  alias SelectoUpdato.DirectWrite

  @limit {"tenant_id", 10}

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for statement <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE items (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), " <>
            "tenant_id INTEGER, name TEXT)",
          "INSERT INTO orders VALUES (1, 'one')",
          "INSERT INTO items VALUES (1, 1, 10, 'ten'), (2, 1, 20, 'twenty')"
        ],
        do: rows(db, statement)

    %{db: db}
  end

  test "an update or delete reaches no row outside", %{db: db} do
    in_schema = put_in(items("items"), [:source, :source_schema], "main")

    for {table, engine, written} <-
          [
            same: {items("items"), items("items")},
            case: {items("items"), items("ITEMS")},
            schema: {items("items"), in_schema},
            engine_schema: {in_schema, items("items")}
          ]
          |> Enum.map(fn {name, {engine, written}} -> {name, engine(db, engine), written} end),
        run <- [:execute, :multi, :direct] do
      assert {table, run, {:ok, _result}} = {table, run, change(run, engine, written, 1, "new")}
      assert {table, run, missing} = {table, run, change(run, engine, written, 99, "new")}
      assert {:error, _error} = missing

      # A row outside answers as a missing one does.
      assert {table, run, change(run, engine, written, 2, "taken")} == {table, run, missing}
      assert rows(db, "SELECT name FROM items ORDER BY id") == [["new"], ["twenty"]]
      rows(db, "UPDATE items SET name = 'ten' WHERE id = 1")
    end

    domain = items("items")
    delete = &(domain |> SelectoUpdato.new() |> SelectoUpdato.delete() |> filter(&1))
    assert {:error, _error} = SelectoUpdato.execute(delete.(2), engine(db, domain))
    assert rows(db, "SELECT count(*) FROM items") == [[2]]
    assert {:ok, _result} = SelectoUpdato.execute(delete.(1), engine(db, domain))
    assert rows(db, "SELECT id FROM items") == [[2]]
  end

  test "an insert stores no row outside, and an upsert is refused", %{db: db} do
    domain = items("items")
    engine = engine(db, domain)
    item = &%{"id" => 9, "order_id" => 1, "tenant_id" => &1, "name" => "nine"}
    insert = &(domain |> SelectoUpdato.new() |> SelectoUpdato.insert(item.(&1)))

    assert {:error, %{details: %{code: :query_rule_violation}}} =
             SelectoUpdato.execute(insert.(20), engine)

    upsert = domain |> SelectoUpdato.new() |> SelectoUpdato.upsert(item.(10))
    upsert = SelectoUpdato.conflict_target(upsert, [:id])
    assert {:error, %{type: :query_enforcement}} = SelectoUpdato.execute(upsert, engine)

    assert rows(db, "SELECT count(*) FROM items") == [[2]]
    assert {:ok, _result} = SelectoUpdato.execute(insert.(10), engine)
  end

  test "a filter that the write's domain cannot take refuses the write", %{db: db} do
    domain = items("items")
    narrow = update_in(domain, [:source, :fields], &List.delete(&1, :tenant_id))
    narrow = update_in(narrow, [:source, :columns], &Map.delete(&1, :tenant_id))
    narrow = update_in(narrow, [:writes, :fields], &Map.delete(&1, :tenant_id))

    for run <- [:execute, :multi, :direct] do
      assert {^run, {:error, _error}} =
               {run, change(run, engine(db, domain), narrow, 1, "new")}
    end

    assert rows(db, "SELECT name FROM items ORDER BY id") == [["ten"], ["twenty"]]
  end

  test "a filter of another table's domain limits no write", %{db: db} do
    engine = engine(db, put_in(items("items"), [:source, :source_table], "orders"))
    assert {:ok, _result} = change(:execute, engine, items("items"), 2, "new")
  end

  test "a nested row of the engine's table stays inside", %{db: db} do
    relationship = %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete],
      domain: items("items"),
      child_key: :order_id,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: true,
      write: %{modes: [:full_set, :delta], create: true, update: true, delete: true}
    }

    orders =
      put_in(domain("orders", id: :integer, name: :string), [:writes, :relationships], %{
        items: relationship
      })

    engine = engine(db, items("items"))

    update = fn items ->
      orders
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(%{"name" => "new", "items" => items})
      |> filter(1)
      |> SelectoUpdato.execute(engine)
    end

    item = %{"id" => 2, "name" => "taken"}
    assert {:error, _error} = update.(%{"mode" => "delta", "update" => [item]})
    assert {:error, _error} = update.(%{"mode" => "delta", "delete" => [%{"id" => 2}]})
    assert {:error, _error} = update.([item])
    assert rows(db, "SELECT id, name FROM items ORDER BY id") == [[1, "ten"], [2, "twenty"]]

    # A synchronized list removes the items inside alone.
    assert {:ok, _result} = update.([])
    assert rows(db, "SELECT id, name FROM items") == [[2, "twenty"]]
  end

  defp change(:execute, engine, domain, id, name) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"name" => name})
    |> filter(id)
    |> SelectoUpdato.execute(engine)
    |> outcome()
  end

  defp change(:multi, engine, domain, id, name) do
    SelectoUpdato.multi()
    |> SelectoUpdato.multi_update(:item, domain, filters: [{"id", id}], changes: %{name: name})
    |> SelectoUpdato.run(engine)
    |> outcome()
  end

  defp change(:direct, engine, domain, id, name) do
    command = %{
      "operation" => "update",
      "relation" => "root",
      "assignments" => %{"name" => name},
      "predicate" => %{"field" => "id", "op" => "eq", "value" => id},
      "returning" => []
    }

    domain |> DirectWrite.execute(engine, command) |> outcome()
  end

  defp outcome({:error, error}), do: {:error, {error.type, error.message, error.details}}
  defp outcome(result), do: {elem(result, 0), :done}

  defp filter(operation, id), do: SelectoUpdato.filter(operation, {"id", id})

  defp engine(db, domain) do
    domain |> Map.put(:required_filters, [@limit]) |> Selecto.configure!(db, adapter: Adapter)
  end

  defp rows(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp items(table),
    do: domain(table, id: :integer, order_id: :integer, tenant_id: :integer, name: :string)

  defp domain(table, columns) do
    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:id]]}
        },
        fields:
          Map.new(columns, fn {name, _type} ->
            {name, %{insertable: true, updatable: name != :id}}
          end)
      }
    }
  end
end
