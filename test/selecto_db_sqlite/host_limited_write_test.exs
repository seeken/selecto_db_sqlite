defmodule SelectoDBSQLite.HostLimitedWriteTest do
  @moduledoc """
  A host's limits on an engine hold for every write that runs on it, also for one
  that was not built from the engine's query.

  Line 1 is acme's at S1, line 2 acme's at S2 and line 3 another tenant's at S1.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @rows [[1, "acme", "S1", "old"], [2, "acme", "S2", "old"], [3, "beta", "S1", "old"]]
  @site {"site_id", "S1"}

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    sql(
      db,
      "CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id TEXT, site_id TEXT, note TEXT)"
    )

    reset(db)

    %{
      db: db,
      engine: domain() |> Selecto.configure!(db, adapter: Adapter) |> Selecto.with_tenant("acme")
    }
  end

  test "a second tenant cannot be made optional", %{db: db, engine: engine} do
    domain = put_in(domain(), [:writes, :scope, :tenant], %{field: :site_id, required: false})

    assert {:error, %{code: :invalid_domain}} = Selecto.configure(domain, db, adapter: Adapter)

    result =
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.filter({"id", 2})
      |> SelectoUpdato.update(%{note: "new"})
      |> SelectoUpdato.execute(engine)

    assert @rows == sql(db, "SELECT * FROM lines")
    assert {:error, %{code: :invalid_domain, message: message}} = result
    assert message =~ "leave it out"
  end

  test "two tenants share a site but each sees only its own line", %{db: db} do
    sql(db, "CREATE TABLE sites (id TEXT PRIMARY KEY, name TEXT)")
    sql(db, "INSERT INTO sites VALUES ('S1', 'North')")

    site = %{
      source_table: "sites",
      primary_key: :id,
      fields: [:id, :name],
      columns: %{id: %{type: :string}, name: %{type: :string}},
      associations: %{}
    }

    domain =
      domain()
      |> put_in([:source, :associations, :site], %{
        queryable: :sites,
        field: :site,
        owner_key: :site_id,
        related_key: :id
      })
      |> put_in([:schemas, :sites], site)
      |> put_in([:joins, :site], %{type: :left, name: "site"})

    for {tenant, id} <- [{"acme", 1}, {"beta", 3}] do
      assert {:ok, {[[^id, "North"]], _, _}} =
               domain
               |> Selecto.configure!(db, adapter: Adapter)
               |> Selecto.with_tenant(tenant)
               |> Selecto.filter({"site_id", "S1"})
               |> Selecto.select(["id", "site.name"])
               |> Selecto.execute()
    end

    invalid = put_in(domain, [:writes, :scope, :tenant, :required], false)

    for validate <- [true, false] do
      assert {:error, %{code: :invalid_domain}} =
               Selecto.configure(invalid, db, adapter: Adapter, validate: validate)
    end
  end

  test "the host must supply both tenants with or without the flag", %{db: db} do
    for tenant <- [%{field: :site_id}, %{field: :site_id, required: true}] do
      reset(db)
      domain = put_in(domain(), [:writes, :scope, :tenant], tenant)
      engine = domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.with_tenant("acme")

      update =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.filter({"site_id", "S1"})
        |> SelectoUpdato.update(%{note: "new"})

      scoped = Selecto.Tenant.host_filter(engine, @site)
      assert {:ok, _} = SelectoUpdato.execute(update, scoped)
      assert sql(db, "SELECT * FROM lines") == [[1, "acme", "S1", "new"] | tl(@rows)]

      reset(db)
      assert {:error, %{code: :missing_tenant_scope}} = SelectoUpdato.execute(update, engine)
      assert @rows == sql(db, "SELECT * FROM lines")
    end
  end

  for {name, limit} <- [
        host_filter: quote(do: &Selecto.Tenant.host_filter/2),
        require_tenant_filter: quote(do: &Selecto.Tenant.require_tenant_filter/2),
        mark_host_scope:
          quote(do: &(&1 |> Selecto.filter(&2) |> Selecto.Tenant.mark_host_scope()))
      ] do
    test "#{name} limits writes that were not built from the engine", %{db: db, engine: engine} do
      for filter <- [@site, {"site_id", {:in, ["S1", "S9"]}}, {:not, {"site_id", "S2"}}] do
        engine = unquote(limit).(engine, filter)

        for {name, write} <- writers(engine) do
          reset(db)
          assert {name, {:ok, _result}} = {name, write.(1)}
          refute sql(db, "SELECT * FROM lines") == @rows

          reset(db)
          assert {name, {:error, _error}} = {name, write.(2)}
          assert {name, {:error, _error}} = {name, write.(3)}
          assert {name, sql(db, "SELECT * FROM lines")} == {name, @rows}
        end

        insert = &(SelectoUpdato.new(domain()) |> SelectoUpdato.insert(line(&1, &2)))
        assert {:error, _error} = SelectoUpdato.execute(insert.(8, "S2"), engine)
        assert {:ok, _result} = SelectoUpdato.execute(insert.(8, "S1"), engine)
      end

      # As a write that is built from the engine.
      engine = unquote(limit).(engine, @site)
      upsert = domain() |> SelectoUpdato.new() |> SelectoUpdato.upsert(line(1, "S1"))
      assert {:error, error} = SelectoUpdato.execute(upsert, engine)
      assert %{code: :query_enforcement_unsupported_operation} = error
    end
  end

  test "a tenant named twice does not limit an upsert", %{db: db, engine: engine} do
    engine = Selecto.Tenant.host_filter(engine, {"tenant_id", "acme"})
    upsert = domain() |> SelectoUpdato.new() |> SelectoUpdato.upsert(line(1, "S1"))

    refute match?(
             {:error, %{code: :query_enforcement_unsupported_operation}},
             SelectoUpdato.execute(upsert, engine)
           )

    assert [_, _, _] = sql(db, "SELECT id FROM lines")
  end

  test "filters within the context's tenant limit every write", %{db: db, engine: engine} do
    context = %{tenant: %{tenant_id: "acme", required_filters: [@site]}}

    for engine <- [engine, domain() |> Selecto.configure!(db, adapter: Adapter)],
        {name, write} <- writers(engine, context: context),
        name != :direct do
      reset(db)
      assert {name, {:ok, _result}} = {name, write.(1)}

      reset(db)
      assert {name, {:error, _error}} = {name, write.(2)}
      assert {name, {:error, _error}} = {name, write.(3)}
      assert {name, sql(db, "SELECT * FROM lines")} == {name, @rows}
    end
  end

  defp writers(engine, opts \\ []) do
    changes = %{"note" => "new"}
    new = fn id -> domain() |> SelectoUpdato.new() |> SelectoUpdato.filter({"id", id}) end

    [
      update:
        &(&1 |> new.() |> SelectoUpdato.update(changes) |> SelectoUpdato.execute(engine, opts)),
      delete: &(&1 |> new.() |> SelectoUpdato.delete() |> SelectoUpdato.execute(engine, opts)),
      batch: fn id ->
        SelectoUpdato.multi()
        |> SelectoUpdato.multi_update(:line, domain(), filters: [{"id", id}], changes: changes)
        |> SelectoUpdato.Multi.run(engine, opts)
      end,
      direct: fn id ->
        command = %{
          "relation" => "root",
          "operation" => "update",
          "assignments" => changes,
          "predicate" => %{"field" => "id", "op" => "eq", "value" => id}
        }

        options = [tenant: %{tenant_id: "acme"}]
        SelectoUpdato.DirectWrite.execute(domain(), engine, command, options)
      end
    ]
  end

  defp line(id, site),
    do: %{"id" => id, "tenant_id" => "acme", "site_id" => site, "note" => "new"}

  defp reset(db) do
    sql(db, "DELETE FROM lines")

    values =
      Enum.map_join(@rows, ", ", fn [id | text] -> "(#{id}, '#{Enum.join(text, "', '")}')" end)

    sql(db, "INSERT INTO lines VALUES " <> values)
  end

  defp domain do
    columns = %{
      id: %{type: :integer},
      tenant_id: %{type: :string},
      site_id: %{type: :string},
      note: %{type: :string}
    }

    %{
      name: "lines",
      source: %{
        source_table: "lines",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        scope: %{tenant: %{field: :tenant_id, required: true}},
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:id, :tenant_id]], update: [:note]}
        },
        fields: %{
          id: %{insertable: true},
          tenant_id: %{insertable: true},
          site_id: %{insertable: true},
          note: %{insertable: true, updatable: true}
        }
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
