Code.require_file("test/support/parent_type_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.ParentTypeCasesTest do
  # A key that names a row of one table or another by a type column, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.ParentTypeCases

  setup_all do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}
    Cases.create_tables(db, "INTEGER NOT NULL DEFAULT (1000 + abs(random() % 1000000))")
    %{db: db}
  end
end
