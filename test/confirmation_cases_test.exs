Code.require_file("test/support/confirmation_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.ConfirmationCasesTest do
  # The shared cases of a person's confirmation, on SQLite.
  use ExUnit.Case, async: false
  use SelectoTest.ConfirmationCases

  alias SelectoDBSQLite.Adapter

  setup_all do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    db = %{adapter: Adapter, connection: connection, time: "TEXT", second: nil}
    create(db)
    %{db: db}
  end
end
