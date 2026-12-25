Code.require_file("test/support/tenant_bytes_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.TenantBytesTest do
  use ExUnit.Case, async: true

  use SelectoTest.TenantBytesCases, database: "sqlite"

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    %{db: %{adapter: SelectoDBSQLite.Adapter, connection: connection}}
  end
end
