defmodule SelectoDBSQLite.ParentTenantShapesTest do
  @moduledoc """
  An order and its lines declare one or two tenant columns, by several names.

  The lines are held to the row of their order by the only column of both, or by those of
  one name. Where neither says which column of the order is that of the lines, no line is
  written.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @shapes [
    {["org"], ["org"], :paired},
    {["org"], ["tenant_id"], :paired},
    {["org"], ["org", "site_id"], :paired},
    {["org", "site_id"], ["org"], :paired},
    {["org", "site_id"], ["org", "region"], :paired},
    {["org"], ["tenant_id", "site_id"], :unknown},
    {["tenant_id", "site_id"], ["org"], :unknown},
    {["tenant_id", "site_id"], ["org", "region"], :unknown}
  ]

  @ours 7
  @theirs 8

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)
    %{db: db}
  end

  for {above, below, known} <- @shapes, host <- [:nothing, :list, :tenant] do
    @tag shape: %{above: above, below: below, known: known, host: host}

    test "#{Enum.join(above, " and ")} over #{Enum.join(below, " and ")}, host gives #{host}",
         %{db: db, shape: shape} do
      for associated? <- [true, false],
          scoped? <- [true, false],
          {name, way, lines} <- writes(shape) do
        create_tables(db, shape)
        before = lines(db)

        outcome =
          with {:ok, engine} <- configure(db, shape, way, associated?, scoped?),
               {:ok, _result} <- update(engine, lines) do
            :stored
          else
            {:error, %{code: code}} -> code
            {:error, other} -> other
          end

        label = {name, associated?, scoped?, outcome}
        # Line 10 is ours.
        assert {label, tl(before) -- lines(db)} == {label, []}
        assert {label, length(lines(db)) <= 2} == {label, true}

        if shape.known == :unknown do
          assert {label, lines(db)} == {label, before}

          assert outcome in [
                   :invalid_domain,
                   :missing_tenant_scope,
                   :unbound_child_tenant,
                   :trusted_scope_unbound_child
                 ]
        end
      end
    end
  end

  defp writes(shape) do
    foreign = Map.new(shape.below, &{&1, @theirs})

    [
      {"a change", :delta, %{"update" => [%{"id" => 18, "qty" => 9}]}},
      {"a new line", :delta, %{"create" => [Map.merge(foreign, %{"id" => 12, "qty" => 9})]}},
      {"a full set", :sync, []}
    ]
  end

  defp update(engine, lines) do
    engine.domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{"qty" => 9, "lines" => lines})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.expected_cardinality({:exactly, 1})
    |> SelectoUpdato.execute(engine)
  end

  defp configure(db, shape, way, associated?, scoped?) do
    domain = orders(shape, way, associated?, scoped?)
    engine = Selecto.configure!(domain, db, adapter: Adapter)
    list = &for(column <- &1, do: {column, {:in, [@ours, @theirs]}})

    {:ok,
     case shape.host do
       :nothing ->
         engine

       :list ->
         Selecto.with_tenant(engine, %{required_filters: list.(shape.above)})

       :tenant ->
         Selecto.with_tenant(engine, %{tenant_id: @ours, required_filters: list.(tl(shape.above))})
     end}
  rescue
    error in Selecto.Error -> {:error, error}
    error in ArgumentError -> {:error, {:raised, error.message}}
  end

  defp orders(shape, way, associated?, scoped?) do
    lines = domain("lines", shape.below, scoped?, %{})

    owned = %{
      writable: true,
      ownership: :owned,
      cardinality: :many,
      parent_key: "id",
      child_key: "order_id",
      identity_fields: ["id"],
      delete_missing: way == :sync,
      allowed_ops: [:insert, :update, :delete],
      write:
        if(way == :sync,
          do: %{modes: [:full_set], omission: :delete_missing},
          else: %{modes: [:delta], omission: :unchanged}
        ),
      domain: lines
    }

    orders = domain("orders", shape.above, scoped?, %{"lines" => owned})

    link = %{
      queryable: :lines,
      field: :lines,
      owner_key: :id,
      related_key: :order_id,
      cardinality: :many
    }

    if associated?,
      do: %{
        orders
        | schemas: %{lines: lines.source},
          source: %{orders.source | associations: %{lines: link}}
      },
      else: orders
  end

  defp domain(table, columns, scoped?, relationships) do
    fields = ["id", "order_id", "qty" | columns]
    enabled = %{enabled: true}

    scope =
      if tl(columns) != [] or scoped?,
        do: %{scope: %{tenant: %{field: List.last(columns), required: true}}},
        else: %{}

    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: "id",
        tenant_field: hd(columns),
        fields: fields,
        columns: Map.new(fields, &{&1, %{type: :integer}}),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes:
        Map.merge(scope, %{
          operations: %{insert: enabled, update: enabled, delete: enabled},
          fields: Map.new(fields, &{&1, %{insertable: true, updatable: true}}),
          relationships: relationships
        })
    }
  end

  defp create_tables(db, shape) do
    values = fn columns, tenant -> Enum.map_join(columns, ", ", fn _column -> tenant end) end

    for {table, columns} <- [{"orders", shape.above}, {"lines", shape.below}] do
      sql(db, "DROP TABLE IF EXISTS #{table}")
      typed = Enum.map_join(columns, ", ", &"#{&1} INTEGER")

      sql(
        db,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, order_id INTEGER, qty INTEGER, #{typed})"
      )
    end

    sql(db, "INSERT INTO orders VALUES (1, NULL, 1, #{values.(shape.above, @ours)})")
    sql(db, "INSERT INTO lines VALUES (10, 1, 1, #{values.(shape.below, @ours)})")
    sql(db, "INSERT INTO lines VALUES (18, 1, 1, #{values.(shape.below, @theirs)})")
  end

  defp lines(db), do: sql(db, "SELECT * FROM lines ORDER BY id")

  defp sql(db, statement) do
    {:ok, result} = Adapter.execute(db, statement, [], [])
    result.rows
  end
end
