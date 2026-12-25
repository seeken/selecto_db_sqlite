Code.require_file("test/support/stored_rule_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.StoredRuleTest do
  # A data rule holds for the row as it is stored, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.StoredRuleCases, reads: true

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(connection) end)
    %{db: %{adapter: SelectoDBSQLite.Adapter, connection: connection}}
  end
end
