Code.require_file("test/support/or_on_top_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.OrOnTopTest do
  # A condition with an OR on top lifts no limit, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.OrOnTopCases

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(connection) end)
    %{db: %{adapter: SelectoDBSQLite.Adapter, connection: connection}}
  end
end
