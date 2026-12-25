defmodule SelectoDBSQLite.AbortedTransactionTest do
  # SQLite can roll a whole transaction back by itself when a statement fails.
  # What follows must not commit piece by piece, and the lease must end.
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.{Adapter, ConnectionOwner}

  @aborted :transaction_aborted
  # A write that fails and ends its transaction.
  @fatal "INSERT OR ROLLBACK INTO items VALUES (1)"

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    sql(connection, "CREATE TABLE items (id INTEGER PRIMARY KEY)")
    sql(connection, "INSERT INTO items VALUES (1)")
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{connection: connection}
  end

  test "a swallowed failure cannot commit the rest of the transaction", context do
    assert {:error, %Selecto.Error{details: %{category: @aborted}}} =
             Adapter.transaction(context.connection, fn conn ->
               sql(conn, "INSERT INTO items VALUES (2)")
               assert {:error, _} = Adapter.execute(conn, @fatal, [], [])
               assert Adapter.in_transaction?(conn)

               for statement <- ["INSERT INTO items VALUES (3)", "SELECT 1", "BEGIN"],
                   do: assert_aborted(Adapter.execute(conn, statement, [], []))

               assert_aborted(Adapter.execute_query(conn, "SELECT 1", [], []))
               assert_aborted(Adapter.stream(conn, "SELECT 1", [], []))
               assert_aborted(Adapter.transaction(conn, fn _ -> {:ok, :nested} end))
               {:ok, :done}
             end)

    assert_released(context.connection)
    assert sql(context.connection, "SELECT id FROM items") == [[1]]
  end

  test "an interrupted write ends its transaction too", context do
    endless =
      "INSERT INTO items WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n) " <>
        "SELECT i FROM n"

    assert {:error, %Selecto.Error{details: %{category: @aborted}}} =
             Adapter.transaction(context.connection, fn conn ->
               assert {:error, :timeout} = Adapter.execute(conn, endless, [], timeout: 50)
               assert_aborted(Adapter.execute(conn, "INSERT INTO items VALUES (0)", [], []))
               {:ok, :done}
             end)

    assert sql(context.connection, "SELECT id FROM items") == [[1]]
  end

  test "a nested frame is aborted with the transaction around it", context do
    assert {:error, %Selecto.Error{details: %{category: @aborted}}} =
             Adapter.transaction(context.connection, fn outer ->
               assert {:error, _} =
                        Adapter.transaction(outer, fn inner ->
                          Adapter.execute(inner, @fatal, [], [])
                        end)

               assert_aborted(Adapter.execute(outer, "INSERT INTO items VALUES (4)", [], []))
               {:ok, :done}
             end)

    assert_released(context.connection)
    assert sql(context.connection, "SELECT id FROM items") == [[1]]
  end

  test "a host's ROLLBACK unwinds its aborted frame and ends the lease", context do
    conn = context.connection
    sql(conn, "BEGIN")
    sql(conn, "SAVEPOINT inner_frame")
    assert {:error, _} = Adapter.execute(conn, @fatal, [], [])
    assert_aborted(Adapter.execute(conn, "ROLLBACK TO inner_frame", [], []))
    assert_aborted(Adapter.execute(conn, "RELEASE inner_frame", [], []))
    assert_aborted(Adapter.execute(conn, "INSERT INTO items VALUES (5)", [], []))

    assert {:ok, %{rows: [], columns: [], num_rows: 0}} =
             Adapter.execute(conn, "/* gap */ ROLLBACK", [], [])

    refute Adapter.in_transaction?(conn)
    assert_released(conn)
    sql(conn, "INSERT INTO items VALUES (6)")
    assert sql(conn, "SELECT id FROM items") == [[1], [6]]
  end

  test "a host's COMMIT of an aborted frame fails and ends the lease", context do
    conn = context.connection
    sql(conn, "BEGIN")
    sql(conn, "INSERT INTO items VALUES (7)")
    assert {:error, _} = Adapter.execute(conn, @fatal, [], [])
    assert_aborted(Adapter.execute(conn, "COMMIT", [], []))
    assert_released(conn)
    assert sql(conn, "SELECT id FROM items") == [[1]]
  end

  test "a savepoint-only host frame unwinds with its last savepoint", context do
    conn = context.connection
    sql(conn, "SAVEPOINT host")
    assert {:error, _} = Adapter.execute(conn, @fatal, [], [])
    assert_aborted(Adapter.execute(conn, "ROLLBACK TO host", [], []))
    assert_aborted(Adapter.execute(conn, "RELEASE host", [], []))
    assert_released(conn)
  end

  test "a failure that keeps the transaction does not abort it", context do
    assert {:ok, :done} =
             Adapter.transaction(context.connection, fn conn ->
               assert {:error, _} = Adapter.execute(conn, "INSERT INTO items VALUES (1)", [], [])
               sql(conn, "INSERT INTO items VALUES (8)")
               {:ok, :done}
             end)

    assert sql(context.connection, "SELECT id FROM items") == [[1], [8]]
  end

  test "waiting for the lease is finite and leaves nothing queued", context do
    conn = context.connection
    previous = Application.get_env(:selecto_db_sqlite, :acquire_timeout)
    Application.put_env(:selecto_db_sqlite, :acquire_timeout, 50)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:selecto_db_sqlite, :acquire_timeout, previous),
        else: Application.delete_env(:selecto_db_sqlite, :acquire_timeout)
    end)

    sql(conn, "BEGIN")
    test = self()

    waiter =
      Task.async(fn ->
        results = [
          Adapter.execute(conn, "INSERT INTO items VALUES (9)", [], []),
          Adapter.execute_query(conn, "SELECT 1", [], []),
          Adapter.transaction(conn, fn _ -> {:ok, :never} end)
        ]

        send(test, :waited)
        receive do: (:finish -> results)
      end)

    assert_receive :waited, 30_000
    sql(conn, "COMMIT")

    # The waiter is still alive: a lease granted to it late would block this.
    assert_released(conn)
    send(waiter.pid, :finish)

    for result <- Task.await(waiter) do
      assert {:error, %Selecto.Error{type: :timeout_error} = error} = result
      assert error.details.category == :connection_acquire_timeout
    end

    assert sql(conn, "SELECT id FROM items") == [[1]]
  end

  test "in_transaction? is about the calling process", context do
    conn = context.connection
    refute Adapter.in_transaction?(conn)

    Adapter.transaction(conn, fn tx ->
      assert Adapter.in_transaction?(tx)
      assert Adapter.in_transaction?(%{adapter: Adapter, connection: tx})
      refute Task.await(Task.async(fn -> Adapter.in_transaction?(tx) end))
      {:ok, :done}
    end)

    refute Adapter.in_transaction?(conn)

    # One the host opened past the adapter.
    :ok = Exqlite.Sqlite3.execute(conn, "BEGIN")
    assert Adapter.in_transaction?(conn)
    :ok = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
    refute Adapter.in_transaction?(conn)
    refute Adapter.in_transaction?(:pool)
  end

  test "control statements are recognised past comments and nothing else is" do
    for {sql, command} <- [
          {"BEGIN IMMEDIATE", "BEGIN"},
          {" ;-- note\n/* x */ commit", "COMMIT"},
          {"END TRANSACTION", "END"},
          {"release s", "RELEASE"},
          {"SELECT 'BEGIN'", nil},
          {"-- BEGIN", nil},
          {"BEGINNING", nil},
          {"", nil}
        ],
        do: assert(ConnectionOwner.control_command(sql) == command)
  end

  defp assert_aborted(result) do
    assert {:error, %Selecto.Error{type: :query_error} = error} = result
    assert error.details.category == @aborted
  end

  # Another process gets the connection at once.
  defp assert_released(conn) do
    other = Task.async(fn -> Adapter.execute(conn, "SELECT 1", [], []) end)
    assert {:ok, {:ok, %{rows: [[1]]}}} = Task.yield(other, 1_000) || Task.shutdown(other)
  end

  defp sql(connection, text) do
    assert {:ok, %{rows: rows}} = Adapter.execute(connection, text, [], [])
    rows
  end
end
