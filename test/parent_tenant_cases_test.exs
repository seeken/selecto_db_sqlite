Code.require_file("test/support/parent_tenant_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.ParentTenantCasesTest do
  use ExUnit.Case, async: true
  use SelectoTest.ParentTenantCases

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection, repeated: :refused}
    %{db: db}
  end
end
