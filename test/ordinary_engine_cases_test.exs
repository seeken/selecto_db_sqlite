Code.require_file("test/support/ordinary_engine_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.OrdinaryEngineCasesTest do
  # The limits of a format 3 domain in the ordinary engine, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.OrdinaryEngineCases, adapter: SelectoDBSQLite.Adapter
end
