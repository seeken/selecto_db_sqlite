Code.require_file("test/support/write_safety_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.WriteSafetyCasesTest do
  # The shared write-safety cases, on SQLite in memory.
  use ExUnit.Case, async: false
  use SelectoTest.WriteSafetyCases

  alias SelectoDBSQLite.Adapter

  setup_all do
    {:ok, connection} = Adapter.connect(database: ":memory:")

    recorder =
      WriteSafetyCases.record([{Exqlite.Sqlite3, :prepare, 2}, {Exqlite.Sqlite3, :execute, 2}])

    db = %{adapter: Adapter, connection: connection, recorder: recorder}
    WriteSafetyCases.create_tables(db, "INTEGER PRIMARY KEY")
    %{db: db}
  end
end
