Code.require_file("test/support/child_condition_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.ChildConditionCasesTest do
  # Children written through an association that takes only some of them, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.ChildConditionCases

  setup_all do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    id = "INTEGER NOT NULL DEFAULT (1000 + abs(random() % 1000000))"

    # A graph takes the key of a parent only from a column that is unique by itself.
    db = %{connection: connection, id: id, keys: "PRIMARY KEY (tenant_id, id), UNIQUE (id)"}
    %{db: Map.put(db, :adapter, SelectoDBSQLite.Adapter)}
  end
end
