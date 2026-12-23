defmodule SelectoDBSQLite.CollatedQueryWriteTest do
  @moduledoc """
  A write that a query limits changes the rows that the query shows. The caller's
  filters keep the column's collation, the host's compare text as it is stored.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # {id, site} of the table; its collation takes the first two as equal.
  @rows [{1, "acme"}, {2, "ACME"}, {3, "beta"}]

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    sql(
      db,
      "CREATE TABLE collated_sites (id INTEGER PRIMARY KEY, site TEXT COLLATE NOCASE, touched INTEGER)"
    )

    %{db: db}
  end

  test "a write changes the rows that its query shows", %{db: db} do
    for {host, engine} <- engines(db), {caller, filter} <- filters() do
      reset(db)
      query = Selecto.filter(engine, filter)
      shown = read(query)

      for operation <- [:update, :delete] do
        changed = write(db, operation, &SelectoUpdato.enforce_query(&1, query), engine)
        assert {host, caller, operation, changed} == {host, caller, operation, shown}
      end
    end
  end

  # An insert has no row to find: the query must show the one that it leaves.
  test "an insert is admitted when its query shows the new row", %{db: db} do
    for collation <- ["NOCASE", "RTRIM"],
        :ok <- [collate(db, collation)],
        {host, engine} <- engines(db),
        {caller, filter} <- filters(),
        site <- ["acme", "ACME", "beta", "acme "] do
      query = Selecto.filter(engine, filter)

      sql(db, "DELETE FROM collated_sites")
      sql(db, "INSERT INTO collated_sites VALUES (1, '#{site}', 0)")
      shown = read(query)

      sql(db, "DELETE FROM collated_sites")
      result = insert(site, [query], engine)
      stored = db |> sql("SELECT id FROM collated_sites") |> List.flatten()

      assert {host, caller, site, stored} == {host, caller, site, shown}
      assert {host, caller, site, elem(result, 0)} == {host, caller, site, outcome(shown)}
    end
  end

  test "an insert outside a host's limit is refused, whatever the caller filters by", %{db: db} do
    for collation <- ["NOCASE", "RTRIM"],
        :ok <- [collate(db, collation)],
        {host, engine} <- exact_engines(db),
        filter <- [{"site", "acme"}, {"site", {:in, ["acme", "ACME"]}}, {"site", {:!=, "x"}}] do
      caller = engine.domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.filter(filter)

      for {guards, queries} <- [
            one: [Selecto.filter(engine, filter)],
            host_first: [engine, caller],
            caller_first: [caller, engine]
          ],
          site <- ["ACME", "Acme", "acme ", "ácme"] do
        sql(db, "DELETE FROM collated_sites")

        result = insert(site, queries, engine)

        assert {host, filter, guards, site, elem(result, 0)} ==
                 {host, filter, guards, site, :error}

        assert sql(db, "SELECT id FROM collated_sites") == []
      end

      sql(db, "DELETE FROM collated_sites")
      assert {:ok, _result} = insert("acme", [engine, caller], engine)
    end
  end

  defp insert(site, queries, engine) do
    write =
      SelectoUpdato.new(engine.domain)
      |> SelectoUpdato.insert(%{"id" => 1, "site" => site, "touched" => 0})

    queries
    |> Enum.reduce(write, &SelectoUpdato.enforce_query(&2, &1))
    |> SelectoUpdato.execute(engine)
  end

  defp collate(db, collation) do
    sql(db, "DROP TABLE collated_sites")

    sql(
      db,
      "CREATE TABLE collated_sites (id INTEGER PRIMARY KEY, site TEXT COLLATE #{collation}, touched INTEGER)"
    )

    :ok
  end

  defp outcome([]), do: :error
  defp outcome(_shown), do: :ok

  test "a write's own filters compare like those of a query", %{db: db} do
    for {host, engine} <- engines(db),
        filter <- [{"site", "acme"}, {"site", "!=", "acme"}, {"site", :in, ["acme", "beta"]}] do
      query =
        case filter do
          {field, operator, value} -> Selecto.filter(engine, {field, {operator, value}})
          filter -> Selecto.filter(engine, filter)
        end

      reset(db)
      shown = read(query)
      changed = write(db, :update, &SelectoUpdato.filter(&1, filter), engine)
      assert {host, filter, changed} == {host, filter, shown}
    end
  end

  # The caller may know the host's limit and filter by it too.
  test "an equal filter of the caller's leaves the host's limit exact", %{db: db} do
    unlimited = Selecto.configure!(domain(), db, adapter: Adapter)

    for {host, engine} <- exact_engines(db),
        filter <- [{"site", "acme"}, {"site", {:in, ["acme"]}}] do
      both = Selecto.filter(engine, filter)
      caller = engine.domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.filter(filter)

      for {guards, queries, targets} <- [
            {:caller, [caller], [engine]},
            {:one, [both], [engine, unlimited]},
            {:host_first, [engine, caller], [engine, unlimited]},
            {:caller_first, [caller, engine], [engine, unlimited]}
          ],
          running <- targets,
          operation <- [:update, :delete] do
        limit =
          &Enum.reduce(queries, &1, fn query, write ->
            SelectoUpdato.enforce_query(write, query)
          end)

        changed = write(db, operation, limit, %{running | domain: engine.domain})

        assert {host, filter, guards, operation, changed} ==
                 {host, filter, guards, operation, [1]}
      end
    end
  end

  test "an unequal filter of two guards keeps the meaning of each", %{db: db} do
    engine = Selecto.configure!(domain(), db, adapter: Adapter)
    caller = Selecto.filter(engine, {"site", {:!=, "acme"}})
    host = Selecto.Tenant.host_filter(engine, {"site", {:!=, "acme"}})

    for {first, second} <- [{host, caller}, {caller, host}] do
      limit = &(&1 |> SelectoUpdato.enforce_query(first) |> SelectoUpdato.enforce_query(second))
      assert write(db, :update, limit, engine) == [3]
    end
  end

  # Each limits to "acme" as it is stored. Only a tenant needs a declared field.
  defp exact_engines(db) do
    acme = {"site", "acme"}
    declared = put_in(domain(), [:source, :tenant_field], :site)

    limits = [
      host: &Selecto.Tenant.host_filter(&1, acme),
      required: &Selecto.Tenant.require_tenant_filter(&1, acme),
      tenant_filter: &Selecto.with_tenant(&1, %{required_filters: [acme]})
    ]

    tenant = &Selecto.with_tenant(&1, %{tenant_id: "acme", tenant_field: "site"})

    for {domain, limits} <- [{domain(), limits}, {declared, [{:tenant, tenant} | limits]}],
        {name, limit} <- limits do
      {name, domain |> Selecto.configure!(db, adapter: Adapter) |> limit.()}
    end
  end

  defp filters do
    [
      equal: {"site", "acme"},
      in: {"site", {:in, ["acme", "x"]}},
      unequal: {"site", {:!=, "acme"}},
      not_in: {"site", {:not_in, ["acme", "x"]}},
      not_equal: {:not, {"site", "acme"}},
      or: {:or, [{"site", {:!=, "ACME"}}, {"id", 9}]},
      other: {"site", "ACME"}
    ]
  end

  defp engines(db) do
    declared = put_in(domain(), [:source, :tenant_field], :site)
    engine = Selecto.configure!(domain(), db, adapter: Adapter)

    [
      none: engine,
      one: Selecto.Tenant.host_filter(engine, {"site", "ACME"}),
      two: Selecto.Tenant.host_filter(engine, {"site", {:in, ["acme", "ACME", "x"]}}),
      all: Selecto.Tenant.require_tenant_filter(engine, {"site", {:!=, "x"}}),
      same: Selecto.Tenant.host_filter(engine, {"site", "acme"}),
      same_unequal: Selecto.Tenant.host_filter(engine, {"site", {:!=, "acme"}}),
      required_unequal: Selecto.Tenant.require_tenant_filter(engine, {"site", {:!=, "acme"}}),
      # The host's condition on its own in a group is not the caller's equal one.
      any_of: Selecto.Tenant.host_filter(engine, {:or, [{"site", "acme"}, {"site", "beta"}]}),
      all_of:
        Selecto.Tenant.host_filter(engine, {:and, [{"site", "acme"}, {"site", {:!=, "x"}}]}),
      none_of: Selecto.Tenant.host_filter(engine, {:not, {:or, [{"site", "ACME"}, {"id", 9}]}}),
      not_all_of:
        Selecto.Tenant.host_filter(
          engine,
          {:not, {:and, [{"site", {:!=, "acme"}}, {"id", {:!=, 9}}]}}
        ),
      same_not: Selecto.Tenant.host_filter(engine, {:not, {"site", "acme"}}),
      domain:
        Selecto.configure!(Map.put(domain(), :required_filters, [{"site", {:!=, "beta"}}]), db,
          adapter: Adapter
        ),
      tenant:
        declared
        |> Selecto.configure!(db, adapter: Adapter)
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "site"})
    ]
  end

  defp read(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(["id"]) |> Selecto.order_by(["id"]) |> Selecto.execute()

    List.flatten(rows)
  end

  # The rows that a write changes on the engine.
  defp write(db, operation, limit, engine) do
    reset(db)
    write = SelectoUpdato.new(engine.domain)

    write =
      if operation == :update,
        do: SelectoUpdato.update(write, %{"touched" => 1}),
        else: SelectoUpdato.delete(write)

    write
    |> limit.()
    |> SelectoUpdato.expected_cardinality(:many)
    |> SelectoUpdato.execute(engine)

    left = db |> sql("SELECT id FROM collated_sites WHERE touched = 0") |> List.flatten()
    for {id, _site} <- @rows, id not in left, do: id
  end

  defp reset(db) do
    values = Enum.map_join(@rows, ", ", fn {id, site} -> "(#{id}, '#{site}', 0)" end)
    sql(db, "DELETE FROM collated_sites")
    sql(db, "INSERT INTO collated_sites VALUES " <> values)
  end

  defp domain do
    columns = %{id: %{type: :integer}, site: %{type: :string}, touched: %{type: :integer}}

    %{
      name: "Sites",
      source: %{
        source_table: "collated_sites",
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true, bulk: true},
          delete: %{enabled: true, bulk: true}
        },
        fields: %{
          id: %{insertable: true},
          site: %{insertable: true},
          touched: %{insertable: true, updatable: true}
        }
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
