defmodule SelectoDBSQLite.GuardQueryTest do
  @moduledoc """
  A write guarded by a query changes no row that the query does not show: what
  a write can't repeat of the query is refused before any SQL.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter
  alias SelectoUpdato.DirectWrite

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    for statement <- [
          "CREATE TABLE regions (id INTEGER PRIMARY KEY)",
          "CREATE TABLE groups (id INTEGER PRIMARY KEY, region_id INTEGER, name TEXT)",
          "CREATE TABLE items (id INTEGER PRIMARY KEY, group_id INTEGER, size INTEGER, " <>
            "tags TEXT, touched INTEGER)",
          "INSERT INTO groups VALUES (1, NULL, 'first')",
          "INSERT INTO items VALUES (1, 1, 5, '[1]', 0), (2, 2, 5, '[]', 0), (3, NULL, 5, '[]', 0)"
        ],
        do: sql(db, statement)

    engine = items() |> configure(db) |> Selecto.select(["id"])
    %{db: db, engine: engine, query: Selecto.filter(engine, {"size", 5})}
  end

  test "parts that a write can't repeat are refused on every route", context do
    command = %{
      "relation" => "root",
      "operation" => "update",
      "assignments" => %{"touched" => 1},
      "predicate" => %{"field" => "size", "op" => "eq", "value" => 5}
    }

    for {name, part, query} <- refused(context) do
      assert {name, {:error, error}} = {name, guard(context.engine, query)}
      assert {name, :query_rule_unsupported_source} == {name, error.code}
      assert {name, true} == {name, hd(error.details.parts) =~ part}
      assert error.message =~ part

      assert {name, {:error, %{code: :query_rule_unsupported_source}}} =
               {name, DirectWrite.execute(items(), context.engine, command, query: query)}

      assert {name, []} == {name, touched(context.db)}
    end
  end

  test "the refused queries would show fewer rows", context do
    for {name, _part, query} <- refused(context), name in ~w(joined subquery cte values recursive
          lateral selected ordered under_inner)a do
      assert {name, {:ok, {rows, _columns, _aliases}}} = {name, Selecto.execute(query)}
      assert {name, [1]} == {name, rows |> Enum.map(&hd/1) |> Enum.uniq()}
    end
  end

  test "parts that leave the rows alone are accepted",
       %{engine: engine, query: query} = context do
    for {name, query} <- [
          plain: query,
          ordered: Selecto.order_by(query, [{:desc, "size"}]),
          limited: query |> Selecto.order_by(["id"]) |> Selecto.limit(1) |> Selecto.offset(1),
          left: Selecto.join(query, :other, join_options(:left)),
          left_selected:
            query |> Selecto.join(:other, join_options(:left)) |> Selecto.select(["other.id"]),
          functions:
            Selecto.select(query, [
              {:coalesce, ["size", {:func, "length", ["tags"]}]},
              {:case, [{{"size", 5}, {:literal, 1}}], {:literal, 0}}
            ]),
          by_key: query |> Selecto.group_by(["id", "size"]) |> Selecto.select([{:count, "*"}]),
          window: Selecto.window_function(query, :sum, ["size"], over: [order_by: ["id"]]),
          not_equal: Selecto.filter(query, {"size", {:neq, 6}}),
          unused: Selecto.with_values(query, [[1]], columns: ["id"], as: "listed")
        ] do
      assert {name, {:ok, _result}} = {name, guard(engine, query)}
      assert {name, [1, 2, 3]} == {name, touched(context.db)}
      sql(context.db, "UPDATE items SET touched = 0")
    end
  end

  test "what the domain adds to the query counts, but not to an engine", context do
    for {name, part, added} <- [
          {:selected, ~s(inner join "group"), %{required_selected: ["id", "group.name"]}},
          {:ordered, ~s(inner join "group"), %{required_order_by: ["group.name"]}},
          {:grouped, "grouping", %{required_group_by: ["size"]}}
        ] do
      domain = Map.merge(items(), added)
      engine = configure(domain, context.db)
      query = Selecto.filter(engine, {"size", 5})
      update = &SelectoUpdato.update(&1, %{"touched" => 1})

      assert {name, {:error, %{code: :query_rule_unsupported_source} = error}} =
               {name,
                domain
                |> SelectoUpdato.new()
                |> update.()
                |> SelectoUpdato.filter({"size", 5})
                |> SelectoUpdato.enforce_query(query)
                |> SelectoUpdato.execute(engine)}

      assert error.message =~ part
      assert {name, []} == {name, touched(context.db)}

      for write <- [
            engine |> Selecto.write() |> update.(),
            domain
            |> SelectoUpdato.new()
            |> update.()
            |> SelectoUpdato.enforce_query(Selecto.Tenant.mark_host_scope(query),
              host_scope: true
            )
          ] do
        write = SelectoUpdato.filter(write, {"id", 1})
        assert {name, {:ok, _result}} = {name, SelectoUpdato.execute(write, engine)}
        assert {name, [1]} == {name, touched(context.db)}
        sql(context.db, "UPDATE items SET touched = 0")
      end
    end
  end

  test "a write keeps to every query that guards it", context do
    %{db: db, engine: engine, query: query} = context
    first = Selecto.filter(engine, {"id", {:in, [1, 2]}})
    limited = Selecto.Tenant.host_filter(engine, {"id", 1})
    required = Selecto.Tenant.require_tenant_filter(engine, {"id", 1})
    marked = engine |> Selecto.filter({"id", 1}) |> Selecto.Tenant.mark_host_scope()
    update = &SelectoUpdato.update(&1, %{"touched" => 1})
    write = items() |> SelectoUpdato.new() |> update.()
    guard = &SelectoUpdato.enforce_query/2
    host = &SelectoUpdato.enforce_query(&1, &2, host_scope: true)

    for {name, write, ids} <-
          [
            both: {write |> guard.(first) |> guard.(query), [1, 2]},
            reversed: {write |> guard.(query) |> guard.(first), [1, 2]},
            host_scope: {write |> host.(limited) |> guard.(query), [1]},
            then_host_scope: {write |> guard.(query) |> host.(limited), [1]},
            host_filter:
              {write |> guard.(Selecto.filter(limited, {"size", 5})) |> guard.(query), [1]},
            engine: {limited |> Selecto.write() |> update.() |> guard.(query), [1]},
            required: {required |> Selecto.write() |> update.() |> guard.(query), [1]},
            marked: {marked |> Selecto.write() |> update.() |> guard.(query), [1]}
          ]
          |> Enum.map(fn {name, {write, ids}} -> {name, write, ids} end) do
      write = SelectoUpdato.filter(write, {"size", 5})
      assert {name, {:ok, _result}} = {name, SelectoUpdato.execute(write, engine)}
      assert {name, ids} == {name, touched(db)}
      sql(db, "UPDATE items SET touched = 0")
    end

    joined = Selecto.join(query, :other, join_options(:inner))
    other = groups() |> configure(db) |> Selecto.filter({"id", 1})

    for {first, code} <- [
          {joined, :query_rule_unsupported_source},
          {other, :query_source_mismatch},
          {engine, :query_enforcement_requires_filter}
        ],
        guards <- [[first, query], [query, first]] do
      write = Enum.reduce(guards, write, &SelectoUpdato.enforce_query(&2, &1))

      assert {:error, %{code: ^code}} =
               write |> SelectoUpdato.filter({"size", 5}) |> SelectoUpdato.execute(engine)

      assert touched(db) == []
    end
  end

  test "a new row satisfies every query that guards it", %{db: db, engine: engine, query: query} do
    write =
      items()
      |> SelectoUpdato.new()
      |> SelectoUpdato.enforce_query(Selecto.filter(engine, {"group_id", 1}))
      |> SelectoUpdato.enforce_query(query)

    for {group, size} <- [{1, 6}, {2, 5}] do
      assert {:error, %{code: :query_rule_violation}} =
               write
               |> SelectoUpdato.insert(%{"group_id" => group, "size" => size})
               |> SelectoUpdato.execute(engine)
    end

    assert {:ok, _result} =
             write
             |> SelectoUpdato.insert(%{"group_id" => 1, "size" => 5})
             |> SelectoUpdato.execute(engine)

    assert [[4]] = sql(db, "SELECT COUNT(*) FROM items")
  end

  test "a filter means the same to the query and the write", %{db: db, engine: engine} do
    other = fn change -> items() |> change.() |> configure(db) end
    column = fn change -> &update_in(&1.source.columns.size, change) end

    computed = %{"size" => %{type: :integer, select: {:coalesce, ["group_id", {:literal, 0}]}}}
    expression = %{kind: :expression, expression: ["field", "id"]}

    for {name, domain} <- [
          custom: &Map.put(&1, :custom_columns, computed),
          computed: column.(&Map.put(&1, :computed, expression)),
          type: column.(&%{&1 | type: :string}),
          stored: column.(&Map.put(&1, :epoch_storage, :unix_seconds)),
          renamed: &Map.put(&1, :columns, %{group_id: %{id: "size"}, size: %{id: "other"}})
        ],
        # The write reads the stored column, even in the query's own domain.
        own <- if(name in [:type, :stored], do: [items()], else: [items(), domain.(items())]) do
      source = other.(domain)

      for write <- [
            fn -> guard(engine, Selecto.filter(source, {"size", 5}), own) end,
            fn ->
              own
              |> SelectoUpdato.new()
              |> SelectoUpdato.update(%{"touched" => 1})
              |> SelectoUpdato.filter({"id", 1})
              |> SelectoUpdato.execute(Selecto.Tenant.host_filter(source, {"size", 5}))
            end
          ] do
        assert {name, {:error, %{code: :query_source_mismatch, details: %{fields: ["size"]}}}} =
                 {name, write.()}

        assert {name, []} == {name, touched(db)}
      end
    end

    # A query that is grouped by a computed key shows other rows too.
    size = %{kind: :expression, expression: ["field", "size"]}
    key = other.(&put_in(&1.source.columns.id[:computed], size))
    grouped = key |> Selecto.filter({"size", 5}) |> Selecto.group_by(["id"])
    assert {:error, %{code: :query_source_mismatch}} = guard(engine, grouped)

    labelled = other.(column.(&Map.put(&1, :label, "Size")))
    assert {:ok, _result} = guard(engine, Selecto.filter(labelled, {"size", 5}))
  end

  # Limits that no engine's domain explains: the domain's own, and an engine's on a
  # field that its domain doesn't declare.
  test "a limit that only the write's domain reads takes stored columns", %{db: db} do
    expression = %{kind: :expression, expression: ["field", "id"]}
    without = update_in(items().source, &%{&1 | fields: &1.fields -- [:size]})
    without = update_in(without.source.columns, &Map.delete(&1, :size))
    without = configure(without, db)
    limit = {"size", 5}
    tenant = %{tenant_id: "acme", required_filters: [limit]}

    for {name, change} <- [
          custom: &Map.put(&1, :custom_columns, %{"size" => %{type: :integer, select: "id"}}),
          computed: &put_in(&1.source.columns.size[:computed], expression),
          renamed: &Map.put(&1, :columns, %{group_id: %{id: "size"}, size: %{id: "other"}}),
          stored: & &1
        ],
        {by, domain, engine} <- [
          {:domain, Map.put(items(), :required_filters, [limit]), configure(items(), db)},
          {:require, items(), Selecto.Tenant.require_tenant_filter(without, limit)},
          {:with_tenant, items(), Selecto.with_tenant(without, tenant)}
        ],
        multi? <- [false, true] do
      domain = change.(domain)
      filter = {"id", 1}
      changes = %{"touched" => 1}

      result =
        if multi? do
          SelectoUpdato.multi()
          |> SelectoUpdato.multi_update(:write, domain, filters: [filter], changes: changes)
          |> SelectoUpdato.run(engine)
        else
          domain
          |> SelectoUpdato.new()
          |> SelectoUpdato.filter(filter)
          |> SelectoUpdato.update(changes)
          |> SelectoUpdato.execute(engine)
        end

      expected = if name == :stored, do: [1], else: []
      assert {name, by, multi?, expected} == {name, by, multi?, touched(db)}
      assert {name, by, name == :stored} == {name, by, match?({:ok, _}, result)}
      unless name == :stored, do: assert(inspect(result) =~ "query_source_mismatch")
      sql(db, "UPDATE items SET touched = 0")
    end
  end

  test "the keys of a refused query guard the write instead", context do
    for {name, _part, query} <- refused(context), name in [:joined, :lateral, :selected] do
      # As docs/updato/overview.md shows it, also where a column comes first.
      query = update_in(query.set.selected, &["size" | &1])
      {:ok, rows} = query |> Selecto.select(["id"]) |> Selecto.Context.all()
      ids = rows |> Enum.map(& &1.id) |> Enum.uniq()
      guard = Selecto.filter(context.engine, {"id", {:in, ids}})
      assert {name, {:ok, _result}} = {name, guard(context.engine, guard)}
      assert {name, [1]} == {name, touched(context.db)}
      sql(context.db, "UPDATE items SET touched = 0")
    end
  end

  test "a write refuses what it would ignore of its engine", context do
    %{engine: engine, query: query} = context

    ignored =
      for {name, part, query} <- refused(context),
          name not in ~w(selected ordered aggregated counted totalled collected in_case expanded series)a,
          do: {name, part, query}

    for {name, part, engine} <- [{:filter, "an ordinary filter", query} | ignored] do
      error = assert_raise Selecto.Error, fn -> Selecto.write(engine) end
      assert {name, :query_rule_unsupported_source} == {name, error.code}
      assert {name, true} == {name, Enum.any?(error.details.parts, &(&1 =~ part))}
      assert error.message =~ "SelectoUpdato.enforce_query/2"
    end

    for engine <- [
          engine,
          engine |> Selecto.order_by(["size"]) |> Selecto.limit(1),
          Selecto.Tenant.host_filter(engine, {"size", 5}),
          query |> Selecto.Tenant.mark_host_scope()
        ] do
      assert {:ok, _result} =
               Selecto.write(engine)
               |> SelectoUpdato.update(%{"touched" => 1})
               |> SelectoUpdato.filter({"id", 1})
               |> SelectoUpdato.execute()
    end
  end

  defp refused(%{db: db, engine: engine, query: query}) do
    groups = groups() |> configure(db) |> Selecto.select(["id"])

    named = fn name ->
      [type: :inner, source: name, on: on("id"), fields: %{id: %{type: :integer}}]
    end

    [
      {:joined, ~s(inner join "other"), Selecto.join(query, :other, join_options(:inner))},
      {:subquery, ~s(inner join "sub"),
       Selecto.join_subquery(query, :sub, groups, type: :inner, on: on("id"))},
      {:cte, ~s(inner join "found"),
       query
       |> Selecto.with_cte("found", fn -> groups end)
       |> Selecto.join(:found, named.("found"))},
      {:values, ~s(inner join "listed"),
       query
       |> Selecto.with_values([[1]], columns: ["id"], as: "listed")
       |> Selecto.join(:listed, named.("listed"))},
      {:recursive, ~s(inner join "tree"),
       query
       |> Selecto.with_recursive_cte("tree",
         base_query: fn -> Selecto.filter(groups, {"id", 1}) end,
         recursive_query: fn _tree -> Selecto.filter(groups, {"id", -1}) end
       )
       |> Selecto.join(:tree, named.("tree"))},
      {:lateral, ~s(inner lateral join "tag"),
       Selecto.lateral_join(query, :inner, {:unnest, "tags"}, "tag")},
      {:selected, ~s(inner join "group"), Selecto.select(query, ["group.name"])},
      {:ordered, ~s(inner join "group"), Selecto.order_by(query, ["group.name"])},
      {:set, "set operation", Selecto.intersect(query, Selecto.filter(engine, {"id", 1}))},
      {:under_inner, ~s(inner join "group"), Selecto.join(query, :region)},
      {:grouped, "grouping", Selecto.group_by(query, ["size"])},
      {:aggregated, "aggregate", Selecto.select(query, [{:min, "id"}])},
      {:counted, "aggregate", Selecto.select(query, [{:count, "*"}])},
      {:totalled, "aggregate", Selecto.select(query, [{:func, "TOTAL", ["id"]}])},
      {:collected, "aggregate", Selecto.json_select(query, {:json_agg, "id", as: "ids"})},
      {:in_case, "aggregate",
       Selecto.select(query, [{:case, [{{"size", 5}, {:max, "id"}}], {:literal, 0}}])},
      {:expanded, ~s(function "unnest"), Selecto.select(query, [{:unnest, "tags"}])},
      {:series, ~s(function "generate_series"),
       query
       |> Selecto.select([{:upper, {:func, "generate_series", [1, "size"]}}])
       |> Selecto.group_by(["id"])},
      {:qualified, "QUALIFY",
       query
       |> Selecto.window_function(:row_number, [], over: [order_by: ["id"]], as: "place")
       |> Selecto.qualify({"place", 1})},
      {:json, "JSON filter", Selecto.json_filter(query, {:json_exists, "tags", "$[0]"})}
    ]
  end

  defp guard(engine, query, domain \\ items()) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"touched" => 1})
    |> SelectoUpdato.filter({"size", 5})
    |> SelectoUpdato.enforce_query(query)
    |> SelectoUpdato.execute(engine)
  end

  defp join_options(type),
    do: [type: type, source: "groups", on: on("id"), fields: %{id: %{type: :integer}}]

  defp on(field), do: [%{left: "group_id", right: field}]

  defp touched(db),
    do: List.flatten(sql(db, "SELECT id FROM items WHERE touched = 1 ORDER BY id"))

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp items do
    "items"
    |> domain(id: :integer, group_id: :integer, size: :integer, tags: :jsonb, touched: :integer)
    |> put_in([:source, :associations, :group], %{
      queryable: :groups,
      field: :group,
      owner_key: :group_id,
      related_key: :id
    })
    |> put_in([:schemas, :groups], groups().source)
    |> put_in([:schemas, :groups, :associations, :region], %{
      queryable: :regions,
      field: :region,
      owner_key: :region_id,
      related_key: :id
    })
    |> put_in([:schemas, :regions], domain("regions", id: :integer).source)
    |> put_in([:joins, :group], %{
      type: :inner,
      name: "group",
      joins: %{region: %{type: :left, name: "region"}}
    })
    |> Map.put(:writes, %{
      operations: %{
        insert: %{enabled: true},
        update: %{enabled: true, expected_cardinality: :many}
      },
      fields: %{
        touched: %{updatable: true},
        group_id: %{insertable: true},
        size: %{insertable: true}
      }
    })
  end

  defp groups, do: domain("groups", id: :integer, region_id: :integer, name: :string)

  defp domain(table, types) do
    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Keyword.keys(types),
        redact_fields: [],
        columns: Map.new(types, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
