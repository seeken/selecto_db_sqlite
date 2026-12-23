Code.require_file(
  "test/support/relationship_unique_cases.exs",
  Mix.Project.deps_paths()[:selecto]
)

defmodule SelectoDBSQLite.RelationshipUniqueCasesTest do
  # `unique_by` on a relationship, on SQLite in memory.
  use ExUnit.Case, async: true
  # SQLite cannot lock the row that an upsert of the parent finds.
  use SelectoTest.RelationshipUniqueCases,
    pending: [
      "an insert of an upsert twice",
      "an upsert of the stored parent with a stored name",
      "an upsert of the stored parent with a new name"
    ]

  setup_all do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{adapter: SelectoDBSQLite.Adapter, connection: connection}
    Cases.create_tables(db, "INTEGER PRIMARY KEY")
    %{db: db}
  end
end
