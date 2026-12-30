Code.require_file("test/support/key_reference_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.KeyReferenceCasesTest do
  # Columns of a row's own key that name rows of other tables, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.KeyReferenceCases, adapter: SelectoDBSQLite.Adapter
end
