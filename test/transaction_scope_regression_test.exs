defmodule SelectoDBSQLite.TransactionScopeRegressionTest do
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.Adapter

  setup do
    {connection, engine} = engine()
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{connection: connection, engine: engine}
  end

  test "a rescued lazy read failure rolls back earlier writes", context do
    assert {:error, %Selecto.Error{}} =
             Selecto.transaction(context.engine, fn tx ->
               insert(tx, 2)
               {:ok, stream} = bad_stream(tx)
               assert_raise Selecto.Error, fn -> Enum.to_list(stream) end
               :done
             end)

    assert rows(context.connection) == [[1]]
  end

  test "a stream and its suspended continuation expire with their transaction", context do
    assert {:ok, {stream, continuation}} =
             Selecto.transaction(context.engine, fn tx ->
               {:ok, stream} = good_stream(tx)

               {:suspended, [_row], continuation} =
                 Enumerable.reduce(stream, {:cont, []}, fn row, acc ->
                   {:suspend, [row | acc]}
                 end)

               {stream, continuation}
             end)

    assert %Selecto.Error{code: :stale_transaction} =
             assert_raise(Selecto.Error, fn -> Enum.to_list(stream) end)

    assert %Selecto.Error{code: :stale_transaction} =
             assert_raise(Selecto.Error, fn -> continuation.({:cont, []}) end)
  end

  test "another process cannot enumerate a transaction stream", context do
    assert {:ok, :done} =
             Selecto.transaction(context.engine, fn tx ->
               {:ok, stream} = good_stream(tx)

               task =
                 Task.async(fn ->
                   try do
                     {:rows, Enum.to_list(stream)}
                   rescue
                     error in Selecto.Error -> {:refused, error.code}
                   end
                 end)

               result = Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill)
               assert result == {:ok, {:refused, :stale_transaction}}
               :done
             end)
  end

  test "a rescued nested host exception poisons the parent savepoint scope", context do
    assert {:error, %Selecto.Error{}} =
             Selecto.transaction(context.engine, fn outer ->
               insert(outer, 2)

               assert_raise RuntimeError, "inner callback", fn ->
                 Selecto.transaction(outer, fn inner ->
                   insert(inner, 3)
                   raise "inner callback"
                 end)
               end

               :done
             end)

    assert rows(context.connection) == [[1]]
  end

  test "a failure on the outer engine while nested marks the outer frame", context do
    assert {:error, %Selecto.Error{}} =
             Selecto.transaction(context.engine, fn outer ->
               insert(outer, 2)

               assert {:ok, :inner_done} =
                        Selecto.transaction(outer, fn _inner ->
                          {:ok, stream} = bad_stream(outer)
                          assert_raise Selecto.Error, fn -> Enum.to_list(stream) end
                          :inner_done
                        end)

               :done
             end)

    assert rows(context.connection) == [[1]]
  end

  test "unrelated execute, stream and configure refusals do not poison a transaction", context do
    {other_connection, other_engine} = engine()

    try do
      assert {:ok, :done} =
               Selecto.transaction(context.engine, fn tx ->
                 insert(tx, 2)
                 bad = Selecto.select(other_engine, [{:raw_sql, "abs(-9223372036854775808)"}])
                 assert {:error, %Selecto.Error{}} = Selecto.execute(bad)
                 {:ok, stream} = bad_stream(other_engine)
                 assert_raise Selecto.Error, fn -> Enum.to_list(stream) end

                 assert {:error, %Selecto.Error{}} =
                          Selecto.configure(%{}, other_connection, adapter: Adapter)

                 :done
               end)

      assert rows(context.connection) == [[1], [2]]
    after
      Adapter.disconnect(other_connection)
    end
  end

  defp engine do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    {:ok, _} = Adapter.execute(connection, "CREATE TABLE items (id integer)", [], [])
    {:ok, _} = Adapter.execute(connection, "INSERT INTO items VALUES (1)", [], [])

    domain = %{
      name: "transaction scope regression",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        redact_fields: [],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    {connection, Selecto.configure!(domain, connection, adapter: Adapter, rollup_sort_fix: false)}
  end

  defp insert(engine, id) do
    assert {:ok, _} = Adapter.execute(engine.connection, "INSERT INTO items VALUES (?)", [id], [])
  end

  defp rows(connection) do
    {:ok, %{rows: rows}} = Adapter.execute(connection, "SELECT id FROM items ORDER BY id", [], [])
    rows
  end

  defp good_stream(engine), do: Selecto.execute_stream(Selecto.select(engine, [{:raw_sql, "id"}]))

  defp bad_stream(engine),
    do: Selecto.execute_stream(Selecto.select(engine, [{:raw_sql, "abs(-9223372036854775808)"}]))
end
