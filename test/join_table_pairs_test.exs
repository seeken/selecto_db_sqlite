Code.require_file("test/support/join_table_pairs.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.JoinTablePairsTest do
  # A join table that holds a pair twice, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.JoinTablePairs

  setup_all do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}
    Cases.create_tables(db)
    %{db: db}
  end
end
