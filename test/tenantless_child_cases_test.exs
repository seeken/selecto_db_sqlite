Code.require_file("test/support/tenantless_child_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.TenantlessChildCasesTest do
  use ExUnit.Case, async: true
  use SelectoTest.TenantlessChildCases

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}
    Cases.create_tables(db)
    %{db: db}
  end
end
