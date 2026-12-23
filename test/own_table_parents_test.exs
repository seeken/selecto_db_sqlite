Code.require_file("test/support/own_table_parents.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.OwnTableParentsTest do
  use ExUnit.Case, async: true
  use SelectoTest.OwnTableParents

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}
    OwnTableParents.create_tables(db)
    %{db: db}
  end
end
