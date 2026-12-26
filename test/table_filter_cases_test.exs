Code.require_file("test/support/table_filter_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.TableFilterCasesTest do
  # Tables that state filters of their own, on SQLite.
  use ExUnit.Case, async: true
  use SelectoTest.TableFilterCases

  setup do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    db = %{connection: connection, adapter: SelectoDBSQLite.Adapter}
    FilterCases.fill(db)
    %{db: db}
  end

  # Whether a row stays in the filter cannot be read from the values that a write gives.
  test "a write is refused where the filter of its table reads a computed column", %{db: db} do
    open = %{
      "type" => "boolean",
      "computed" => %{"kind" => "predicate", "expression" => ["eq", "status", "open"]}
    }

    document =
      FilterCases.changed(FilterCases.document("open_writer"), [
        [["source", "columns", "is_open"], open],
        [["writes", "relationships"], %{}],
        [["writes", "constraints"], %{}],
        [["source", "required_filters"], [["is_open", true]]]
      ])

    {:ok, domain} = FilterCases.load(document)
    engine = FilterCases.engine(db, document, 7)
    before = FilterCases.contents(db)

    for {write, change} <- [insert: %{"id" => 90}, update: %{"total" => 11}] do
      new = SelectoUpdato.new(domain)

      operation =
        if write == :insert,
          do: SelectoUpdato.insert(new, change),
          else: new |> SelectoUpdato.filter({"id", 1}) |> SelectoUpdato.update(change)

      assert {:error, error} = SelectoUpdato.execute(operation, engine)
      assert error.details.code == :query_rule_unsupported_field
    end

    assert FilterCases.contents(db) == before
  end

  # 2026-01-01T00:00:00Z and 2026-01-01 00:00:00 are one time, which is not after itself.
  test "a filter on a time compares times", %{db: db} do
    for {table, rows} <- [
          tf_days: "(1, '2026-01-01T00:00:00Z', NULL), (2, '2026-01-01T00:00:01Z', NULL)",
          tf_visits:
            "(1, '2026-01-02 00:00:00', 1), (2, '2026-01-02 00:00:00', 2), (3, '2026-01-01T00:00:00Z', 2)"
        ] do
      FilterCases.sql(
        db,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, at TEXT, day_id INTEGER)"
      )

      FilterCases.sql(db, "INSERT INTO #{table} VALUES #{rows}")
    end

    table = fn name ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "fields" => ["id", "at", "day_id"],
        "columns" => %{
          "id" => %{"type" => "integer"},
          "at" => %{"type" => "utc_datetime"},
          "day_id" => %{"type" => "integer"}
        },
        "associations" => %{},
        "required_filters" => [["gt", "at", "2026-01-01T00:00:00"]]
      }
    end

    day = %{
      "queryable" => "days",
      "owner_key" => "day_id",
      "related_key" => "id",
      "cardinality" => "one"
    }

    document = %{
      "schema_version" => 1,
      "name" => "visits",
      "source" => %{table.("tf_visits") | "associations" => %{"day" => day}},
      "schemas" => %{"days" => table.("tf_days")},
      "joins" => %{"day" => %{"type" => "left"}},
      "writes" => %{
        "scope" => %{"shared" => true},
        "operations" => %{"update" => %{"enabled" => true}},
        "fields" => %{"day_id" => %{"updatable" => true}}
      }
    }

    engine = FilterCases.engine(db, document, nil)

    assert FilterCases.rows(fn -> Selecto.select(engine, ["id", "day.id"]) end) == [
             [1, nil],
             [2, 2]
           ]

    {:ok, domain} = FilterCases.load(document)

    refer = fn day ->
      SelectoUpdato.new(domain)
      |> SelectoUpdato.filter({"id", 2})
      |> SelectoUpdato.update(%{"day_id" => day})
      |> SelectoUpdato.execute(engine)
    end

    assert {:error, %{type: :cardinality_mismatch}} = refer.(1)
    assert {:ok, _stored} = refer.(2)
  end
end
