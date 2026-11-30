defmodule SelectoDBSQLite.CancelQueryTest do
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.{Adapter, QueryGuard}

  @blob_bytes 32 * 1024 * 1024
  @wait 5_000

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    assert {:ok, _} =
             Adapter.execute(
               connection,
               "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT)",
               [],
               []
             )

    %{connection: connection}
  end

  test "killed native read task is finalized before rollback and writer handoff", c do
    cancel_native_work(c.connection, :query)
  end

  test "killed lazy stream step is finalized before rollback and writer handoff", c do
    cancel_native_work(c.connection, :stream)
  end

  test "failed recovery guard restoration quarantines a connection even when rollback succeeds",
       c do
    parent = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        Adapter.transaction(c.connection, fn connection ->
          assert {:ok, _} =
                   Adapter.execute(connection, "INSERT INTO items VALUES(1,'abandoned')", [], [])

          QueryGuard.run(connection, fn ->
            send(parent, :guard_held)

            receive do
              :never -> :ok
            end
          end)
        end)
      end)

    on_exit(fn -> stop(owner) end)
    assert_receive :guard_held, @wait
    # A real host authorizer refuses only PRAGMAs. ROLLBACK can still succeed;
    # it must not be mistaken for successful read-only state restoration.
    assert :ok = Exqlite.Sqlite3.set_authorizer(c.connection, [:pragma])
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, @wait

    assert {:error, :sqlite_connection_state_unavailable} =
             Adapter.execute(c.connection, "INSERT INTO items VALUES(2,'refused')", [], [])

    assert :ok = Exqlite.Sqlite3.set_authorizer(c.connection, [])

    assert {:error, "cannot rollback - no transaction is active"} =
             Exqlite.Sqlite3.execute(c.connection, "ROLLBACK")

    assert native_setting(c.connection) == 1

    assert {:error, :sqlite_connection_state_unavailable} =
             Adapter.execute(c.connection, "SELECT 1", [], [])
  end

  test "failed ordinary guard release retains its snapshot and quarantines new writers", c do
    parent = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            QueryGuard.run(c.connection, fn ->
              send(parent, :guard_held)

              receive do
                :finish -> :done
              end
            end)
          rescue
            error in RuntimeError -> {:restore_failed, error.message}
          end

        send(parent, {:guard_result, result})
      end)

    on_exit(fn -> stop(owner) end)
    assert_receive :guard_held, @wait
    assert :ok = Exqlite.Sqlite3.set_authorizer(c.connection, [:pragma])
    send(owner, :finish)

    assert_receive {:guard_result,
                    {:restore_failed, "SQLite read-only state could not be restored"}},
                   @wait

    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, @wait
    assert :ok = Exqlite.Sqlite3.set_authorizer(c.connection, [])
    assert :ok = QueryGuard.close(c.connection)
    assert native_setting(c.connection) == 0

    assert {:error, :sqlite_connection_state_unavailable} =
             Adapter.execute(c.connection, "INSERT INTO items VALUES(2,'refused')", [], [])
  end

  test "catching failed restoration cannot commit a transaction", c do
    assert_caught_failure_rolls_back(c.connection, :transaction)
  end

  test "catching failed restoration cannot release a nested savepoint", c do
    assert_caught_failure_rolls_back(c.connection, :savepoint)
  end

  defp assert_caught_failure_rolls_back(connection, boundary) do
    if boundary == :savepoint do
      assert {:ok, _} = Adapter.execute(connection, "SAVEPOINT host_scope", [], [])
    end

    assert {:error, :sqlite_connection_state_unavailable} =
             Adapter.transaction(connection, fn conn ->
               assert {:ok, _} =
                        Adapter.execute(
                          conn,
                          "INSERT INTO items VALUES(1,'must roll back')",
                          [],
                          []
                        )

               assert_raise RuntimeError, "SQLite read-only state could not be restored", fn ->
                 QueryGuard.run(conn, fn -> Exqlite.Sqlite3.set_authorizer(conn, [:pragma]) end)
               end

               assert {:error, :sqlite_connection_state_unavailable} =
                        Adapter.execute(conn, "SELECT 1", [], [])

               {:ok, :ignored_failure}
             end)

    assert :ok = Exqlite.Sqlite3.set_authorizer(connection, [])
    assert native_scalar(connection, "SELECT count(*) FROM items") == 0

    assert {:error, :sqlite_connection_state_unavailable} =
             Adapter.execute(connection, "COMMIT", [], [])
  end

  defp cancel_native_work(connection, kind) do
    parent = self()
    sql = "SELECT length(randomblob(?)) FROM items"

    {owner, monitor} =
      spawn_monitor(fn ->
        Adapter.transaction(connection, fn transaction ->
          assert {:ok, _} =
                   Adapter.execute(transaction, "INSERT INTO items VALUES(1,'abandoned')", [], [])

          send(parent, :query_starting)

          case kind do
            :query ->
              Adapter.execute_query(transaction, sql, [@blob_bytes], [])

            :stream ->
              {:ok, stream, _columns} = Adapter.stream(transaction, sql, [@blob_bytes], [])
              Enum.to_list(stream)
          end
        end)
      end)

    on_exit(fn -> stop(owner) end)
    assert_receive :query_starting, @wait
    fetch = await_nif_step(owner, 1_000)
    on_exit(fn -> stop(fetch) end)
    fetch_monitor = Process.monitor(fetch)
    started = System.monotonic_time(:microsecond)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, @wait

    # Do not wait for the fetch task or repair PRAGMAs in the test: acquiring
    # the connection must itself wait for native statement cleanup and rollback.
    assert {:ok, _} =
             Adapter.execute(connection, "INSERT INTO items VALUES(2,'committed')", [], [])

    assert_receive {:DOWN, ^fetch_monitor, :process, ^fetch, reason}, @wait
    assert reason in [:killed, :normal]

    assert {:ok, %{rows: [[2, "committed"]]}} =
             Adapter.execute(connection, "SELECT * FROM items", [], [])

    assert native_setting(connection) == 0
    elapsed = System.monotonic_time(:microsecond) - started
    IO.puts("SQLite #{kind} cancellation: safe writer handoff #{elapsed}us (32 MiB, smoke only)")
  end

  defp await_nif_step(_owner, 0), do: flunk("native read never reached a driver step")

  defp await_nif_step(owner, attempts) do
    assert Process.alive?(owner)
    {:links, links} = Process.info(owner, :links)

    case Enum.find(links, fn pid ->
           is_pid(pid) and
             Process.info(pid, :current_function) ==
               {:current_function, {Exqlite.Sqlite3NIF, :step, 2}}
         end) do
      nil ->
        Process.sleep(1)
        await_nif_step(owner, attempts - 1)

      pid ->
        pid
    end
  end

  defp native_setting(connection), do: native_scalar(connection, "PRAGMA query_only")

  defp native_scalar(connection, sql) do
    {:ok, statement} = Exqlite.Sqlite3.prepare(connection, sql)

    try do
      {:row, [value]} = Exqlite.Sqlite3.step(connection, statement)
      value
    after
      Exqlite.Sqlite3.release(connection, statement)
    end
  end

  defp stop(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, @wait
  end
end
