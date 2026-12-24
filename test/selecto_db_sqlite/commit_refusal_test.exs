defmodule SelectoDBSQLite.CommitRefusalTest do
  # A deferred foreign key and a locked database refuse a COMMIT: the transaction is rolled
  # back. After an error of the file nobody knows what it holds. Needs no server.
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    path =
      Path.join(System.tmp_dir!(), "selecto_commit_#{System.unique_integer([:positive])}.db")

    {:ok, connection} = Adapter.connect(database: path, busy_timeout: 50)
    {:ok, reader} = Adapter.connect(database: path, busy_timeout: 50)

    on_exit(fn ->
      for open <- [connection, reader], do: Adapter.disconnect(open)
      for suffix <- ["", "-journal"], do: File.rm(path <> suffix)
    end)

    for statement <- [
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE places (id INTEGER PRIMARY KEY)",
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, " <>
            "place_id INTEGER REFERENCES places (id) DEFERRABLE INITIALLY DEFERRED)"
        ],
        do: sql(connection, statement)

    %{connection: connection, reader: reader}
  end

  test "a deferred foreign key", %{connection: connection} do
    assert {:error, %{type: :native_constraint_violation} = error} =
             insert(engine(connection), %{id: 1, place_id: 9})

    assert error.details.category == :foreign_key_violation

    assert {:error, error} =
             Selecto.transaction(engine(connection), &insert(&1, %{id: 1, place_id: 9}))

    refute error.code == :transaction_outcome_unknown
    assert_reusable(connection)
  end

  test "a database that another connection reads", context do
    sql(context.reader, "BEGIN")
    sql(context.reader, "SELECT count(*) FROM orders")

    for write <- [
          &insert(&1, %{id: 1}),
          fn engine -> Selecto.transaction(engine, &insert(&1, %{id: 1})) end
        ] do
      assert {:error, error} = write.(engine(context.connection))
      refute error.code == :transaction_outcome_unknown
      refute Adapter.in_transaction?(context.connection)
    end

    sql(context.reader, "COMMIT")
    assert_reusable(context.connection)
  end

  @tag :tmp_dir
  test "a file that cannot be finished", %{tmp_dir: directory} do
    path = Path.join(directory, "orders.db")
    {:ok, connection} = Adapter.connect(database: path)

    sql(
      connection,
      "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, place_id INTEGER)"
    )

    on_exit(fn ->
      File.chmod!(directory, 0o700)
      Adapter.disconnect(connection)
    end)

    # COMMIT writes the row, and then cannot delete the journal.
    assert {:error, error} =
             Selecto.transaction(engine(connection), fn engine ->
               result = insert(engine, %{id: 1})
               File.chmod!(directory, 0o500)
               result
             end)

    assert error.code == :transaction_outcome_unknown
    assert error.details == %{transaction_state: :unknown}
  end

  defp assert_reusable(connection) do
    refute Adapter.in_transaction?(connection)
    assert sql(connection, "SELECT id FROM orders") == []
    assert {:ok, _result} = insert(engine(connection), %{id: 2})
    assert sql(connection, "SELECT id FROM orders") == [[2]]
  end

  defp insert(engine, attrs),
    do: engine |> Selecto.write() |> SelectoUpdato.insert(attrs) |> SelectoUpdato.execute()

  defp sql(connection, statement) do
    {:ok, result} = Adapter.execute(connection, statement, [], [])
    result.rows
  end

  defp engine(connection) do
    columns = %{id: :integer, tenant_id: :integer, place_id: :integer}

    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}},
        fields: Map.new(columns, fn {name, _} -> {name, %{insertable: true}} end),
        scope: %{tenant: %{required: true, field: :tenant_id}}
      }
    }
    |> Selecto.configure!(connection, adapter: Adapter)
    |> Selecto.with_tenant(7)
  end
end
