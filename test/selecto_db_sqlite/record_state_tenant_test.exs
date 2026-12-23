defmodule SelectoDBSQLite.RecordStateTenantTest do
  @moduledoc """
  A data rule on an update reads the stored row first. That read reaches only the
  rows that the write itself does, or the outcome of the rule would tell what a
  row of another tenant holds.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    sql(
      db,
      "CREATE TABLE visits (id INTEGER PRIMARY KEY, tenant_id TEXT COLLATE NOCASE, " <>
        "region TEXT COLLATE NOCASE, note TEXT COLLATE NOCASE, amount INTEGER, revision INTEGER)"
    )

    %{db: db}
  end

  for {limit, tenant, region} <- [{:tenant, "ACME", "eu"}, {:required, "acme", "EU"}] do
    test "a row outside the #{limit} limit by case alone is no row to a rule", %{db: db} do
      for amount <- [-1, 1] do
        sql(db, "DELETE FROM visits")

        sql(
          db,
          "INSERT INTO visits VALUES (7, '#{unquote(tenant)}', '#{unquote(region)}', 'x', #{amount}, 1)"
        )

        assert {:error, %{type: :cardinality_mismatch}} = update(db, {"id", 7})
      end
    end
  end

  test "a row outside the tenant by case alone has no revision", %{db: db} do
    sql(db, "INSERT INTO visits VALUES (7, 'acme', 'eu', 'x', 1, 1)")
    engine = engine(db, &put_in(&1, [:writes, :row_revision], %{column: "revision"}))
    sql(db, "UPDATE visits SET tenant_id = 'ACME'")

    token = Selecto.RowRevision.token(engine.domain, Adapter, %{"id" => 7, "revision" => 1})

    assert {:error, error} =
             engine
             |> Selecto.write()
             |> SelectoUpdato.update(%{"note" => "y"})
             |> SelectoUpdato.filter({"id", 7})
             |> SelectoUpdato.row_revision(token)
             |> SelectoUpdato.execute(engine)

    assert error.message == "revision target is missing"
  end

  test "a caller's own condition keeps the column's collation", %{db: db} do
    sql(db, "INSERT INTO visits VALUES (7, 'acme', 'eu', 'Seen', 1, 1)")
    assert {:ok, _result} = update(db, [{"id", 7}, {"note", "seen"}])
    assert sql(db, "SELECT region, note FROM visits") == [["eu", "y"]]
  end

  defp update(db, filters) do
    engine = engine(db, & &1)

    engine
    |> Selecto.write()
    |> SelectoUpdato.update(%{"note" => "y"})
    |> then(&Enum.reduce(List.wrap(filters), &1, fn f, op -> SelectoUpdato.filter(op, f) end))
    |> SelectoUpdato.execute(engine)
  end

  defp engine(db, change) do
    domain()
    |> change.()
    |> Selecto.configure!(db, adapter: Adapter)
    |> Selecto.with_tenant("acme")
  end

  defp domain do
    columns = %{
      id: %{type: :integer},
      tenant_id: %{type: :string},
      region: %{type: :string},
      note: %{type: :string},
      amount: %{type: :integer},
      revision: %{type: :integer}
    }

    %{
      name: "visits",
      source: %{
        source_table: "visits",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      required_filters: [{"region", "eu"}],
      rules: %{
        schema: "selecto.data_rules.v1",
        definitions: %{valid: %{version: 1, test: %{op: "number.gt", bound: "0"}}},
        normalizers: %{},
        bindings: %{
          valid: %{
            subject: %{scope: :candidate, path: [:amount]},
            operations: [:insert, :update],
            rule: %{id: :valid, version: 1}
          }
        }
      },
      writes: %{
        operations: %{update: %{enabled: true}},
        fields: %{note: %{insertable: true, updatable: true}}
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
