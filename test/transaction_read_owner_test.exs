defmodule SelectoDBSQLite.TransactionReadOwnerTest do
  use ExUnit.Case, async: false

  alias Selecto.Performance.Hooks
  alias SelectoDBSQLite.Adapter

  for hooked? <- [false, true] do
    test "governed reads share the transaction owner with hooks=#{hooked?}" do
      {:ok, connection} = Adapter.connect(database: ":memory:")
      {:ok, _} = Adapter.execute(connection, "CREATE TABLE items (id integer)", [], [])
      {:ok, _} = Adapter.execute(connection, "INSERT INTO items VALUES (1)", [], [])
      snapshot = Hooks.snapshot_hooks()
      Hooks.restore_hooks(%{})
      owner = self()

      try do
        if unquote(hooked?) do
          Hooks.register(:before_execution, fn context ->
            send(owner, {:execution_hook, self()})
            context
          end)
        end

        assert {:ok, :done} =
                 Selecto.transaction(engine(connection), fn tx ->
                   {:ok, _} =
                     Adapter.execute(tx.connection, "INSERT INTO items VALUES (2)", [], [])

                   query = Selecto.select(tx, ["id"])
                   assert {:ok, {rows, _, _}} = Selecto.execute(query, timeout: 1_000)
                   assert Enum.sort(rows) == [[1], [2]]
                   if unquote(hooked?), do: assert_received({:execution_hook, ^owner})

                   assert {:ok, {rows, _, _}, _} =
                            Selecto.execute_with_metadata(query, timeout: 1_000)

                   assert Enum.sort(rows) == [[1], [2]]
                   assert {:ok, 2, _} = Selecto.execute_count_with_metadata(query, timeout: 1_000)
                   task = Task.async(fn -> Selecto.execute(query) end)
                   assert {:error, %Selecto.Error{code: :stale_transaction}} = Task.await(task)
                   :done
                 end)

        assert {:ok, %{rows: [[1], [2]]}} =
                 Adapter.execute(connection, "SELECT id FROM items ORDER BY id", [], [])
      after
        Hooks.restore_hooks(snapshot)
        Adapter.disconnect(connection)
      end
    end
  end

  defp engine(connection) do
    domain = %{
      name: "Transaction read owner",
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

    Selecto.configure!(domain, connection, adapter: Adapter, rollup_sort_fix: false)
  end
end
