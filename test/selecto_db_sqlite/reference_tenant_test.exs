defmodule SelectoDBSQLite.ReferenceTenantTest do
  @moduledoc """
  Which tenants' contacts an order may refer to when a host limits the orders.

  Contact 1 is tenant 1's, contact 2 tenant 2's and contact 3 tenant 3's. The
  order that is written belongs to site 1 and tenant 2.
  """
  use ExUnit.Case, async: true

  alias Selecto.Tenant
  alias SelectoDBSQLite.Adapter

  @unbound_root {:missing_tenant_scope, "missing_tenant_scope"}

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    for statement <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, site_id INTEGER, tenant_id INTEGER, contact_id INTEGER)",
          "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, site_id INTEGER, tenant_id INTEGER, contact_id INTEGER)",
          "CREATE TABLE contacts (id INTEGER PRIMARY KEY, tenant_id INTEGER)",
          "INSERT INTO orders VALUES (1, 1, 2, NULL)",
          "INSERT INTO lines VALUES (5, 1, 1, 2, NULL)",
          "INSERT INTO contacts VALUES (1, 1), (2, 2), (3, 3)"
        ],
        do: {:ok, _result} = Adapter.execute(db, statement, [], [])

    %{db: db}
  end

  test "a reference stays within every limit on the tenant", %{db: db} do
    one = {"tenant_id", 2}
    two = {"tenant_id", {:in, [1, 2]}}
    not_three = {"tenant_id", {:!=, 3}}

    bind = fn engine, id, field ->
      Selecto.with_tenant(engine, %{tenant_id: id, tenant_field: field})
    end

    for {name, declared, limit, allowed} <- [
          {:none, :tenant_id, & &1, [2]},
          {:host_filter, :tenant_id, &Tenant.host_filter(&1, one), [2]},
          {:host_filter, nil, &Tenant.host_filter(&1, one), [2]},
          {:host_filter, :site_id, &Tenant.host_filter(&1, one), [2]},
          {:several, :tenant_id, &Tenant.host_filter(&1, two), [2]},
          {:both, nil, &(&1 |> Tenant.host_filter(two) |> Tenant.host_filter(one)), [2]},
          {:require_tenant_filter, nil, &Tenant.require_tenant_filter(&1, one), [2]},
          {:with_tenant, nil, &Selecto.with_tenant(&1, %{required_filters: [one]}), [2]},
          {:marked, nil, &(&1 |> Selecto.filter(one) |> Tenant.mark_host_scope()), [2]},
          {:no_ids, nil, &Tenant.host_filter(&1, not_three), :refused},
          {:other_column, nil, &Tenant.host_filter(&1, {"site_id", {:>, 0}}), [1, 2, 3]},
          {:bound, :tenant_id, &bind.(&1, 2, "tenant_id"), [2]},
          {:bound, nil, &bind.(&1, 2, "tenant_id"), [2]},
          {:bound_wider, :tenant_id,
           &(&1 |> bind.(2, "tenant_id") |> Tenant.host_filter(not_three)), [2]},
          {:bound_site, :site_id, &bind.(&1, 1, "site_id"), [1]},
          # The contact would have to be of tenant 1, as the site, and of tenant 2.
          {:bound_site, :site_id, &(&1 |> bind.(1, "site_id") |> Tenant.host_filter(one)),
           :refused}
        ],
        reference <- [:association, :foreign_key],
        # A declared foreign key needs a bound tenant.
        reference == :association or name in [:bound, :bound_wider, :bound_site],
        write <- [:insert, :update],
        contact <- [1, 2, 3] do
      engine =
        declared |> orders(reference) |> Selecto.configure!(db, adapter: Adapter) |> limit.()

      result = write(engine, write, contact)

      expected =
        cond do
          allowed == :refused -> {:missing_tenant_scope, "unbound_reference_tenant"}
          # A tenant bound beside a root that declares none limits none of its orders.
          name == :bound and is_nil(declared) and write == :update -> @unbound_root
          contact in allowed -> :ok
          true -> {:cardinality_mismatch, nil}
        end

      assert {name, declared, reference, write, contact, outcome(result)} ==
               {name, declared, reference, write, contact, expected}

      {:ok, %{rows: rows}} =
        Adapter.execute(db, "SELECT contact_id FROM orders WHERE contact_id IS NOT NULL", [], [])

      assert rows == if(expected == :ok, do: [[contact]], else: [])
      {:ok, _result} = Adapter.execute(db, "DELETE FROM orders WHERE id = 9", [], [])
      {:ok, _result} = Adapter.execute(db, "UPDATE orders SET contact_id = NULL", [], [])
    end
  end

  test "the limits of an order hold for what its lines refer to", %{db: db} do
    one = {"tenant_id", 2}
    site = {"site_id", 1}
    not_three = {"tenant_id", {:!=, 3}}
    host = &Tenant.host_filter/2
    required = &Map.put(&1, :required_filters, [one])

    for {name, declared, line_declared, domain_limit, limit, allowed} <- [
          {:none, nil, nil, & &1, & &1, [1, 2, 3]},
          {:host_filter, :tenant_id, nil, & &1, &host.(&1, one), [2]},
          {:host_filter, nil, nil, & &1, &host.(&1, one), [2]},
          {:host_filter, nil, :site_id, & &1, &host.(&1, one), [2]},
          {:domain, :tenant_id, nil, required, & &1, [2]},
          {:several, :tenant_id, :tenant_id, & &1, &host.(&1, {"tenant_id", {:in, [2, 3]}}), [2]},
          # Nothing says that the line has a tenant.
          {:several, nil, nil, & &1, &host.(&1, {"tenant_id", {:in, [2, 3]}}), :refused},
          {:both, :site_id, :site_id, & &1, &(&1 |> host.(site) |> host.(one)), :refused},
          {:no_ids, nil, nil, & &1, &host.(&1, not_three), :refused}
        ],
        contact <- [1, 2, 3],
        {lines, kept} <- [
          {%{"mode" => "delta", "update" => [%{"id" => 5, "contact_id" => contact}]}, 5},
          {%{
             "mode" => "delta",
             "create" => [
               %{"id" => 9, "site_id" => 1, "tenant_id" => 2, "contact_id" => contact}
             ]
           }, 9}
        ] do
      domain = declared |> orders(:association) |> owning(lines(line_declared)) |> domain_limit.()
      engine = domain |> Selecto.configure!(db, adapter: Adapter) |> limit.()

      result =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(%{"site_id" => 1, "lines" => lines})
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(engine)

      expected =
        cond do
          allowed == :refused -> {:missing_tenant_scope, "unbound_reference_tenant"}
          contact in allowed -> :ok
          true -> {:cardinality_mismatch, nil}
        end

      assert {name, declared, line_declared, kept, contact, outcome(result)} ==
               {name, declared, line_declared, kept, contact, expected}

      {:ok, %{rows: rows}} =
        Adapter.execute(db, "SELECT id FROM lines WHERE contact_id IS NOT NULL", [], [])

      assert rows == if(expected == :ok, do: [[kept]], else: [])
      {:ok, _result} = Adapter.execute(db, "DELETE FROM lines WHERE id = 9", [], [])
      {:ok, _result} = Adapter.execute(db, "UPDATE lines SET contact_id = NULL", [], [])
    end
  end

  # The contacts' schema names no tenant; the association pairs the tenants.
  test "a declared foreign key keeps the tenant pair of its association", %{db: db} do
    one = {"tenant_id", 2}

    for {name, limit, allowed} <- [
          {:host_filter, &Tenant.host_filter(&1, one), [2]},
          {:required, &Tenant.require_tenant_filter(&1, one), [2]},
          {:bound, &Selecto.with_tenant(&1, %{tenant_id: 2, tenant_field: "tenant_id"}), [2]},
          {:none, & &1, [1, 2, 3]}
        ],
        write <- [:insert, :update],
        contact <- [1, 2, 3] do
      engine = paired() |> Selecto.configure!(db, adapter: Adapter) |> limit.()

      expected =
        cond do
          name == :bound and write == :update -> @unbound_root
          contact in allowed -> :ok
          true -> {:cardinality_mismatch, nil}
        end

      assert {name, write, contact, outcome(write(engine, write, contact))} ==
               {name, write, contact, expected}

      {:ok, _result} = Adapter.execute(db, "DELETE FROM orders WHERE id = 9", [], [])
      {:ok, _result} = Adapter.execute(db, "UPDATE orders SET contact_id = NULL", [], [])
    end
  end

  test "a reference can be cleared under any limit", %{db: db} do
    engine = Selecto.configure!(orders(nil, :association), db, adapter: Adapter)
    engine = Tenant.host_filter(engine, {"tenant_id", {:!=, 3}})
    assert {:ok, _result} = write(engine, :update, nil)
  end

  defp write(engine, :insert, contact) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.insert(%{
      "id" => 9,
      "site_id" => 1,
      "tenant_id" => 2,
      "contact_id" => contact
    })
    |> SelectoUpdato.execute(engine)
  end

  defp write(engine, :update, contact) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.update(%{"contact_id" => contact})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(engine)
  end

  defp outcome({:ok, _result}), do: :ok

  defp outcome({:error, error}),
    do: {error.type, error.details[:code] && to_string(error.details.code)}

  defp orders(tenant_field, reference) do
    fields = [:id, :site_id, :tenant_id, :contact_id]
    contacts = "contacts" |> source([:id, :tenant_id]) |> Map.put(:tenant_field, :tenant_id)

    writes = %{
      operations: %{insert: %{enabled: true}, update: %{enabled: true}},
      fields: Map.new(fields, &{&1, %{insertable: true, updatable: &1 != :id}})
    }

    domain = %{
      name: "orders",
      source: source("orders", fields),
      schemas: %{contacts: contacts},
      joins: %{},
      writes: writes
    }

    domain =
      if tenant_field, do: put_in(domain, [:source, :tenant_field], tenant_field), else: domain

    case reference do
      :association ->
        put_in(domain, [:source, :associations], %{
          contact: %{
            queryable: :contacts,
            field: :contact,
            owner_key: :contact_id,
            related_key: :id,
            cardinality: :one
          }
        })

      :foreign_key ->
        key = %{
          source: :input,
          references: %{relation: :contacts, field: :id, tenant_field: :tenant_id}
        }

        put_in(domain, [:writes, :constraints], %{foreign_keys: %{contact_id: key}})
    end
  end

  defp paired do
    key = %{source: :input, references: %{relation: :contacts, field: :id}}

    nil
    |> orders(:association)
    |> update_in([:schemas, :contacts], &Map.delete(&1, :tenant_field))
    |> update_in(
      [:source, :associations, :contact],
      &Map.merge(&1, %{source_scope_key: :tenant_id, target_scope_key: :tenant_id})
    )
    |> put_in([:writes, :constraints], %{foreign_keys: %{contact_id: key}})
  end

  defp lines(tenant_field) do
    domain = orders(tenant_field, :association)
    written = %{insertable: true, updatable: true}

    domain
    |> Map.put(:name, "lines")
    |> put_in([:source, :source_table], "lines")
    |> update_in([:source, :fields], &[:order_id | &1])
    |> put_in([:source, :columns, :order_id], %{type: :integer})
    |> put_in([:writes, :fields, :order_id], written)
  end

  defp owning(orders, lines) do
    put_in(orders, [:writes, :relationships], %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        strategy: :sync,
        identity_fields: [:id],
        write: %{modes: [:delta], create: true, update: true}
      }
    })
  end

  defp source(table, fields) do
    %{
      source_table: table,
      primary_key: :id,
      fields: fields,
      redact_fields: [],
      columns: Map.new(fields, &{&1, %{type: :integer}}),
      associations: %{}
    }
  end
end
