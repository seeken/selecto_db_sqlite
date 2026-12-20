defmodule SelectoDBSQLite.WriteTenantBindingTest do
  @moduledoc """
  What binds the tenant of a plain write. Line 1 is acme's, line 2 another tenant's.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)
    sql(db, "CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id TEXT, note TEXT)")
    sql(db, "INSERT INTO lines VALUES (1, 'acme', 'old'), (2, 'zen', 'old')")
    %{db: db}
  end

  test "the tenant options of an execution bind nothing without writes.scope.tenant", %{db: db} do
    for opts <- [[tenant: "acme"], [tenant_id: "acme"], [tenant: %{tenant_id: "acme"}]] do
      assert {:error, error} = write(db, lines(), 2, opts)
      assert error.details.code == :unbound_tenant_option
      assert error.message =~ "Selecto.with_tenant/2"
    end

    assert notes(db) == ["old", "old"]
  end

  test "a domain with tenant_required takes a write only beside a bound tenant", %{db: db} do
    domain = Map.put(lines(), :tenant_required, true)

    for opts <- [[], [tenant: nil], [tenant_id: nil], [context: %{tenant: nil}]] do
      assert {:error, error} = write(db, domain, 2, opts)
      assert error.details.tenant_required
    end

    assert {:ok, _result} = write(db, domain, 1, context: %{tenant_id: "acme"})
    assert {:error, _error} = write(db, domain, 2, context: %{tenant_id: "acme"})
    assert notes(db) == ["new", "old"]

    # Without the requirement, no tenant is a write of every tenant's rows.
    assert {:ok, _result} = write(db, lines(), 2, context: %{tenant: nil})
    assert notes(db) == ["new", "new"]
  end

  test "a trusted required filter on the tenant field binds it as for a read", %{db: db} do
    domain = Map.put(lines(), :tenant_required, true)
    engine = Selecto.configure!(domain, db, adapter: Adapter)
    acme = {"tenant_id", "acme"}

    for {engine, opts} <- [
          {Selecto.with_tenant(engine, %{required_filters: [acme]}), []},
          {Selecto.Tenant.require_tenant_filter(engine, acme), []},
          {engine, [context: %{tenant: %{required_filters: [acme]}}]}
        ] do
      assert {:ok, _result} = write(engine, 1, opts)
      assert {:error, %{type: :cardinality_mismatch}} = write(engine, 2, opts)
    end

    assert notes(db) == ["new", "old"]
  end

  test "a child domain with tenant_required is written only beside a bound tenant", %{db: db} do
    sql(db, "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id TEXT, note TEXT)")
    sql(db, "INSERT INTO orders VALUES (1, 'acme', 'old')")
    sql(db, "UPDATE lines SET note = 'kept'")
    sql(db, "ALTER TABLE lines ADD COLUMN order_id INTEGER")
    sql(db, "UPDATE lines SET order_id = 1")
    domain = orders(Map.put(lines(), :tenant_required, true))
    engine = Selecto.configure!(domain, db, adapter: Adapter)

    assert {:error, error} = clear(engine, [])
    assert error.details.relation == "lines"
    assert length(sql(db, "SELECT id FROM lines")) == 2

    assert {:ok, _result} = clear(Selecto.with_tenant(engine, "acme"), [])
    assert sql(db, "SELECT tenant_id FROM lines") == [["zen"]]
  end

  test "a direct write takes the tenant of its context", %{db: db} do
    engine = Selecto.configure!(lines(), db, adapter: Adapter)
    opts = [context: %{tenant: %{tenant_id: "acme"}}]

    command = fn id ->
      %{
        "relation" => "root",
        "operation" => "update",
        "assignments" => %{"note" => "new"},
        "predicate" => %{"field" => "id", "op" => "eq", "value" => id}
      }
    end

    assert {:error, _error} =
             SelectoUpdato.DirectWrite.execute(lines(), engine, command.(2), opts)

    assert {:error, _error} =
             SelectoUpdato.DirectWrite.execute_batch(lines(), engine, [command.(2)], opts)

    assert {:ok, _result} = SelectoUpdato.DirectWrite.execute(lines(), engine, command.(1), opts)
    assert notes(db) == ["new", "old"]
  end

  # The root declares no tenant: a bound one limits nothing of it.
  test "an engine whose tenant the root cannot take is refused, as for a read", %{db: db} do
    domain = update_in(lines(), [:source], &Map.delete(&1, :tenant_field))
    tenant = %{tenant_id: "acme", tenant_field: "tenant_id"}
    engine = domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.with_tenant(tenant)

    assert {:error, read} = engine |> Selecto.select(["id"]) |> Selecto.execute()
    assert {:error, error} = write(engine, 2, [])
    assert {error.type, read.details.code} == {:missing_tenant_scope, :missing_tenant_scope}

    limited = Selecto.Tenant.host_filter(engine, {"tenant_id", "acme"})
    assert {:ok, _result} = write(limited, 1, [])
    assert {:error, %{type: :cardinality_mismatch}} = write(limited, 2, [])
    assert notes(db) == ["new", "old"]
  end

  test "a tenant that the root cannot take is refused wherever it comes from", %{db: db} do
    domain = update_in(lines(), [:source], &Map.delete(&1, :tenant_field))
    tenant = %{tenant_id: "acme", tenant_field: "tenant_id"}
    engine = Selecto.configure!(domain, db, adapter: Adapter)
    limited = Selecto.Tenant.host_filter(engine, {"tenant_id", "acme"})

    bound =
      &(domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.with_tenant(tenant)
        |> update(&1)
        |> SelectoUpdato.execute(engine))

    for result <- [bound.(2), write(engine, 2, context: tenant), write(engine, 2, tenant: tenant)] do
      assert {:error, %{type: :missing_tenant_scope}} = result
    end

    assert {:error, %{type: :cardinality_mismatch}} = write(limited, 2, context: tenant)
    assert {:ok, _result} = write(limited, 1, context: tenant)
    assert notes(db) == ["new", "old"]

    # A host limit that leaves out the tenant is a mismatch; one that takes more
    # values holds the write to the tenant's rows.
    zen = Selecto.Tenant.host_filter(engine, {"tenant_id", "zen"})
    assert {:error, %{type: :tenant_mismatch}} = write(zen, 2, context: tenant)
    either = Selecto.Tenant.host_filter(engine, {"tenant_id", {:in, ["acme", "zen"]}})
    assert {:error, %{type: :cardinality_mismatch}} = write(either, 2, context: tenant)

    batch = [
      %{
        "relation" => "root",
        "operation" => "update",
        "assignments" => %{"note" => "new"},
        "predicate" => %{"field" => "id", "op" => "eq", "value" => 2}
      }
    ]

    assert {:error, %{details: %{code: :unbound_tenant_option}}} =
             SelectoUpdato.DirectWrite.execute_batch(domain, engine, batch, Map.to_list(tenant))

    assert notes(db) == ["new", "old"]

    # An insert changes no row, but it may not name another tenant.
    domain = put_in(domain, [:writes, :operations, :insert], %{enabled: true})
    engine = Selecto.configure!(domain, db, adapter: Adapter)

    insert = fn row ->
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.insert(row)
      |> SelectoUpdato.execute(engine, context: tenant)
    end

    assert {:error, %{type: :tenant_mismatch}} = insert.(%{"id" => 3, "tenant_id" => "zen"})

    # A tenant on a column that the root has not got binds no insert either.
    assert {:error, %{type: :missing_tenant_scope}} =
             domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.insert(%{"id" => 3, "tenant_id" => "zen"})
             |> SelectoUpdato.execute(engine, context: %{tenant_id: "acme", tenant_field: "site"})

    assert {:ok, _result} = insert.(%{"id" => 3, "tenant_id" => "acme", "note" => "new"})
    assert {:ok, _result} = insert.(%{"id" => 4, "note" => "new"})
    assert sql(db, "SELECT tenant_id FROM lines WHERE id > 2 ORDER BY id") == [["acme"], [nil]]
  end

  defp update(operation, id) do
    operation
    |> SelectoUpdato.update(%{"note" => "new"})
    |> SelectoUpdato.filter({"id", id})
  end

  defp clear(engine, lines) do
    engine.domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"note" => "new", "lines" => lines})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(engine)
  end

  defp write(%Selecto{} = engine, id, opts) do
    engine.domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"note" => "new"})
    |> SelectoUpdato.filter({"id", id})
    |> SelectoUpdato.execute(engine, opts)
  end

  defp write(db, domain, id, opts) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"note" => "new"})
    |> SelectoUpdato.filter({"id", id})
    |> SelectoUpdato.execute(Selecto.configure!(domain, db, adapter: Adapter), opts)
  end

  defp notes(db), do: db |> sql("SELECT note FROM lines ORDER BY id") |> List.flatten()

  defp orders(lines) do
    columns = %{id: %{type: :integer}, tenant_id: %{type: :string}, note: %{type: :string}}

    lines
    |> put_in([:source, :columns, :order_id], %{type: :integer})
    |> update_in([:source, :fields], &[:order_id | &1])
    |> then(fn lines ->
      %{
        name: "orders",
        source: %{
          source_table: "orders",
          primary_key: :id,
          fields: Map.keys(columns),
          redact_fields: [],
          columns: columns,
          associations: %{},
          tenant_field: :tenant_id
        },
        schemas: %{},
        joins: %{},
        writes: %{
          operations: %{update: %{enabled: true}},
          fields: %{note: %{updatable: true}},
          relationships: %{
            lines: %{
              writable: true,
              cardinality: :many,
              ownership: :owned,
              allowed_ops: [:insert, :update, :delete],
              domain:
                put_in(lines, [:writes, :operations], %{
                  insert: %{enabled: true},
                  update: %{enabled: true},
                  delete: %{enabled: true}
                }),
              child_key: :order_id,
              parent_key: :id,
              strategy: :sync,
              identity_fields: [:id],
              delete_missing: true,
              write: %{modes: [:full_set], create: true, update: true, delete: true}
            }
          }
        }
      }
    end)
  end

  defp lines do
    columns = %{id: %{type: :integer}, tenant_id: %{type: :string}, note: %{type: :string}}

    fields =
      Map.new(columns, fn {name, _type} -> {name, %{insertable: true, updatable: name != :id}} end)

    %{
      name: "lines",
      source: %{
        source_table: "lines",
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{},
        tenant_field: :tenant_id
      },
      schemas: %{},
      joins: %{},
      writes: %{operations: %{update: %{enabled: true}}, fields: fields}
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
