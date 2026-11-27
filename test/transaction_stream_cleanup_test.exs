defmodule SelectoDBSQLite.TransactionStreamCleanupTest do
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)
    {:ok, _} = Adapter.execute(connection, "CREATE TABLE items (id integer)", [], [])
    {:ok, _} = Adapter.execute(connection, "INSERT INTO items VALUES (1)", [], [])

    domain = %{
      name: "Stream teardown",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    engine = Selecto.configure!(domain, connection, adapter: Adapter, rollup_sort_fix: false)
    %{engine: engine, connection: connection}
  end

  test "a partly consumed transaction stream restores query_only before commit and reuse", ctx do
    assert {:ok, continuation} = Selecto.transaction(ctx.engine, &suspend/1)
    assert query_only(ctx.connection) == 0
    assert {:ok, _} = Adapter.execute(ctx.connection, "INSERT INTO items VALUES (2)", [], [])
    assert rows(ctx.connection) == [[1], [2]]

    current = suspend(ctx.engine)
    assert query_only(ctx.connection) == 1

    assert %Error{code: :stale_transaction} =
             assert_raise(Error, fn -> continuation.({:halt, []}) end)

    assert query_only(ctx.connection) == 1
    assert {:halted, []} = current.({:halt, []})
    assert query_only(ctx.connection) == 0
  end

  test "a stream acquired inside the first reducer restores guards in acquisition order", ctx do
    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               {:ok, first} = Selecto.execute_stream(Selecto.select(tx, [{:raw_sql, "id"}]))

               assert {:suspended, _, _} =
                        Enumerable.reduce(first, {:cont, []}, fn row, acc ->
                          suspend(tx)
                          {:suspend, [row | acc]}
                        end)

               :done
             end)

    assert query_only(ctx.connection) == 0
    assert {:ok, _} = Adapter.execute(ctx.connection, "INSERT INTO items VALUES (2)", [], [])
    assert rows(ctx.connection) == [[1], [2]]
  end

  test "a partly consumed stream closes before explicit rollback returns", ctx do
    assert {:error, %Error{code: :rolled_back}} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:ok, _} =
                        Adapter.execute(tx.connection, "INSERT INTO items VALUES (2)", [], [])

               suspend(tx)
               Selecto.rollback(tx)
             end)

    assert query_only(ctx.connection) == 0
    assert rows(ctx.connection) == [[1]]
    assert {:ok, _} = Adapter.execute(ctx.connection, "INSERT INTO items VALUES (3)", [], [])
  end

  test "a partly consumed stream closes before the host exception is re-raised", ctx do
    original = ArgumentError.exception("host callback")

    assert assert_raise(ArgumentError, fn ->
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:ok, _} =
                        Adapter.execute(tx.connection, "INSERT INTO items VALUES (2)", [], [])

               suspend(tx)
               raise original
             end)
           end) == original

    assert query_only(ctx.connection) == 0
    assert rows(ctx.connection) == [[1]]
    assert {:ok, _} = Adapter.execute(ctx.connection, "INSERT INTO items VALUES (3)", [], [])
  end

  defp suspend(engine) do
    {:ok, stream} = Selecto.execute_stream(Selecto.select(engine, [{:raw_sql, "id"}]))

    {:suspended, _acc, continuation} =
      Enumerable.reduce(stream, {:cont, []}, fn row, acc ->
        {:suspend, [row | acc]}
      end)

    continuation
  end

  defp query_only(connection) do
    {:ok, %{rows: [[value]]}} = Adapter.execute(connection, "PRAGMA query_only", [], [])
    value
  end

  defp rows(connection) do
    {:ok, %{rows: rows}} = Adapter.execute(connection, "SELECT id FROM items ORDER BY id", [], [])
    rows
  end
end
