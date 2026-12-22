defmodule SelectoDBSQLite.TransactionControlTimeoutTest do
  # BEGIN and COMMIT wait for the database lock under busy_timeout alone: a
  # statement timeout that interrupts one leaves its outcome unknown.
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    path =
      Path.join(System.tmp_dir!(), "selecto_control_#{System.unique_integer([:positive])}.db")

    {:ok, holder} = Adapter.connect(database: path)
    assert {:ok, _} = Adapter.execute(holder, "CREATE TABLE items (id INTEGER)", [], [])

    on_exit(fn ->
      Adapter.disconnect(holder)
      for suffix <- ["", "-journal"], do: File.rm(path <> suffix)
    end)

    %{holder: holder, path: path}
  end

  test "BEGIN outlives the statement timeout while the lock is held", context do
    waiter = connect(context.path, 5_000)
    assert {:ok, _} = Adapter.execute(context.holder, "BEGIN IMMEDIATE", [], [])

    begin = Task.async(fn -> begin_and_rollback(waiter) end)
    refute Task.yield(begin, 300)
    assert {:ok, _} = Adapter.execute(context.holder, "COMMIT", [], [])
    assert {{:ok, _}, {:ok, _}} = Task.await(begin)
  end

  test "busy_timeout still ends the wait, with no transaction left", context do
    waiter = connect(context.path, 50)
    assert {:ok, _} = Adapter.execute(context.holder, "BEGIN IMMEDIATE", [], [])

    assert {:error, reason} = Adapter.transaction(waiter, fn _ -> {:ok, :never} end)
    assert inspect(reason) =~ "locked"
    refute Adapter.in_transaction?(waiter)

    assert {:ok, _} = Adapter.execute(context.holder, "COMMIT", [], [])
    assert {:ok, :now} = Adapter.transaction(waiter, fn _ -> {:ok, :now} end)
  end

  # The owner of a transaction is the process that began it.
  defp begin_and_rollback(connection) do
    began = Adapter.execute(connection, "BEGIN IMMEDIATE", [], timeout: 20)
    {began, Adapter.execute(connection, "ROLLBACK", [], timeout: 0)}
  end

  defp connect(path, busy_timeout) do
    {:ok, connection} = Adapter.connect(database: path, busy_timeout: busy_timeout)
    on_exit(fn -> Adapter.disconnect(connection) end)
    connection
  end
end
