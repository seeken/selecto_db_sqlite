Code.require_file("test/support/several_tenants_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.SeveralTenantsCasesTest do
  use ExUnit.Case, async: true
  use SelectoTest.SeveralTenantsCases

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}

    # An INTEGER PRIMARY KEY of SQLite is in no other key, and an upsert here names one.
    id =
      &if(&1 in ~w(st_orders st_boxes st_profiles st_staff), do: "INT NOT NULL", else: "INTEGER")

    %{db: Map.merge(db, %{name: :sqlite, id: id, text: "TEXT"})}
  end
end
