Code.require_file("test/support/ordinary_engine_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.OrdinaryEngineCasesTest do
  # The limits of a format 3 domain in the ordinary engine, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.OrdinaryEngineCases, adapter: SelectoDBSQLite.Adapter
end

defmodule SelectoDBSQLite.OrdinaryEngineCasesInSchemaTest do
  # The same for a domain that names its tables with their database, as `main.orders`.
  use ExUnit.Case, async: true
  use SelectoTest.OrdinaryEngineCases, adapter: SelectoDBSQLite.Adapter, in_schema: "main"
end
