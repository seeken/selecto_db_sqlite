defmodule SelectoDBSQLite.UpsertDataRulesTest do
  @moduledoc """
  An upsert follows the data rules of an insert, of an update and its own, whether
  or not the row is there.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # A new order and a stored one.
  @ids [9, 1]
  @applying [["insert"], ["update"], ["upsert"], ["insert", "update", "upsert"], []]

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")

    sql(db, "CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER, note TEXT)")

    for {table, key} <- [{"lines", "order_id"}, {"parts", "line_id"}] do
      sql(
        db,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, #{key} INTEGER, amount INTEGER, note TEXT)"
      )
    end

    sql(db, "INSERT INTO orders VALUES (1, 5, 'old'), (2, 5, 'old')")
    sql(db, "INSERT INTO lines VALUES (1, 1, 5, 'old'), (2, 2, 5, 'old')")
    sql(db, "INSERT INTO parts VALUES (1, 1, 5, 'old')")
    %{db: db}
  end

  for scope <- ["input", "candidate", "transaction"], operations <- @applying, id <- @ids do
    @tag scope: scope, operations: operations, id: id
    test "#{scope} rule for #{inspect(operations)} holds an upsert of order #{id}",
         %{db: db} = tags do
      domain = orders(rules: rule(tags.scope, tags.operations))
      before = stored(db)

      assert {:error, %{details: %{code: :data_rule_failed, outcomes: [outcome]}}} =
               upsert(db, domain, %{id: tags.id, amount: -1, note: "new"})

      assert outcome.binding_id == "positive"
      assert stored(db) == before
    end
  end

  for scope <- ["candidate", "transaction"], operations <- @applying, id <- @ids do
    @tag scope: scope, operations: operations, id: id
    test "a good upsert of order #{id} passes a #{scope} rule for #{inspect(operations)}",
         %{db: db} = tags do
      domain = orders(rules: rule(tags.scope, tags.operations))

      assert {:ok, _} = upsert(db, domain, %{id: tags.id, amount: 3, note: "new"})
      assert [[3, "new"]] = sql(db, "SELECT amount, note FROM orders WHERE id = #{tags.id}")

      # A batch knows no rule of the transaction, for any operation.
      if tags.scope == "candidate" do
        assert {:ok, _} = batch(db, domain, [%{id: tags.id, amount: 4}])
        assert [[4, "new"]] = sql(db, "SELECT amount, note FROM orders WHERE id = #{tags.id}")
      end
    end
  end

  for id <- @ids do
    @tag id: id
    test "a candidate rule and the tenant both hold an upsert of order #{id}",
         %{db: db, id: id} do
      sql(db, "DROP TABLE orders")

      sql(
        db,
        "CREATE TABLE orders (id INTEGER NOT NULL, amount INTEGER, note TEXT, " <>
          "tenant_id INTEGER NOT NULL, customer_id INTEGER, PRIMARY KEY (tenant_id, id))"
      )

      sql(db, "CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER)")
      sql(db, "INSERT INTO customers VALUES (1, 7), (2, 8)")
      sql(db, "INSERT INTO orders VALUES (1, 5, 'old', 7, 1), (1, 5, 'old', 8, 2)")
      domain = tenant_orders(rules: rule("candidate", ["insert", "update"]))
      put = &tenant_upsert(db, domain, &1, &2)
      before = stored(db)

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               put.(7, %{id: id, amount: -1, customer_id: 1})

      # The customer of another tenant.
      assert {:error, %{type: :cardinality_mismatch}} =
               put.(7, %{id: id, amount: 3, customer_id: 2})

      assert {:error, %{type: :cardinality_mismatch}} =
               put.(8, %{id: id, amount: 3, customer_id: 1})

      assert stored(db) == before

      assert {:ok, _} = put.(7, %{id: id, amount: 3, customer_id: 1})

      assert [[3, 7, 1]] =
               sql(
                 db,
                 "SELECT amount, tenant_id, customer_id FROM orders WHERE id = #{id} AND tenant_id = 7"
               )

      assert [[5, "old"]] = sql(db, "SELECT amount, note FROM orders WHERE tenant_id = 8")
    end
  end

  for operations <- @applying, id <- @ids do
    @tag operations: operations, id: id
    test "evidence rule for #{inspect(operations)} is not left out for order #{id}",
         %{db: db} = tags do
      domain = orders(rules: rule("evidence", tags.operations))
      before = stored(db)

      assert {:error, %{details: %{code: :required_data_rule_pending}}} =
               upsert(db, domain, %{id: tags.id, amount: 3})

      assert stored(db) == before
    end
  end

  test "a rule for a delete only does not apply", %{db: db} do
    for scope <- ["input", "candidate", "transaction", "evidence"], id <- @ids do
      domain = orders(rules: rule(scope, ["delete"]))
      assert {:ok, _} = upsert(db, domain, %{id: id, amount: -1})
    end
  end

  test "a rule reads the row as the upsert stores it", %{db: db} do
    domain = orders(rules: rule("candidate", ["update"]))
    sql(db, "UPDATE orders SET amount = -5 WHERE id = 1")

    assert {:error, %{details: %{code: :data_rule_failed}}} =
             upsert(db, domain, %{id: 1, note: "new"})
  end

  test "the condition of a rule applies as for the named operation", %{db: db} do
    condition = %{op: "path.test", path: ["note"], test: %{op: "value.eq", value: "checked"}}

    for operation <- ["insert", "update"], id <- @ids do
      rules = put_in(rule("input", [operation]), [:bindings, :positive, :condition], condition)
      domain = orders(rules: rules)

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               upsert(db, domain, %{id: id, amount: -1, note: "checked"})

      assert {:ok, _} = upsert(db, domain, %{id: id, amount: -1, note: "free"})
      sql(db, "DELETE FROM orders WHERE id = 9")
    end
  end

  test "the normalizer of a rule applies as for the named operation", %{db: db} do
    for operation <- ["insert", "update"], id <- @ids do
      domain = orders(rules: trimmed("input", [operation]))
      assert {:ok, _} = upsert(db, domain, %{id: id, amount: 1, note: " kept "})
      assert [["kept"]] = sql(db, "SELECT note FROM orders WHERE id = #{id}")
      sql(db, "DELETE FROM orders WHERE id = 9")
    end
  end

  test "field rules follow their on list", %{db: db} do
    for on <- [["insert"], ["update"]], id <- @ids do
      domain = put_in(orders([]), [:writes, :fields, :amount, :rules], [%{"gt" => 0, "on" => on}])

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               upsert(db, domain, %{id: id, amount: -1})
    end
  end

  test "an action that upserts is held by the rules", %{db: db} do
    before = stored(db)

    for scope <- ["input", "candidate"], operations <- @applying, id <- @ids do
      domain =
        [rules: rule(scope, operations)]
        |> orders()
        |> Map.merge(%{
          capabilities: %{"orders.put" => %{operations: [:action, :upsert]}},
          actions: %{
            put: %{
              type: :detail_action,
              capability: "orders.put",
              inputs: %{amount: %{type: :integer, required: true}},
              execution: %{
                kind: :updato,
                operation: :upsert,
                set: %{id: id, amount: {:input, :amount}}
              }
            }
          }
        })

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               domain
               |> engine(db)
               |> Selecto.action(:put)
               |> SelectoUpdato.target(id)
               |> SelectoUpdato.inputs(%{amount: -1})
               |> SelectoUpdato.execute(capability_resolver: fn _, _, _ -> :enabled end)
    end

    assert stored(db) == before
  end

  test "a batch checks the rules or refuses", %{db: db} do
    before = stored(db)

    for operations <- @applying, id <- @ids do
      input = orders(rules: rule("input", operations))
      candidate = orders(rules: rule("candidate", operations))

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               batch(db, input, [%{id: 8, amount: 1}, %{id: id, amount: -1}])

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               batch(db, candidate, [%{id: id, amount: -1}])

      assert {:error, %{details: %{code: :batch_rule_strategy_unsupported}}} =
               batch(db, candidate, [%{id: 8, amount: 1}, %{id: id, amount: -1}])
    end

    assert stored(db) == before
  end

  for operations <- @applying, line <- [9, 1] do
    @tag operations: operations, line_id: line
    test "rule of a child for #{inspect(operations)} holds an upsert of line #{line}",
         %{db: db} = tags do
      domain = orders(lines: [rules: rule("candidate", tags.operations)])
      before = stored(db)
      given = &%{"mode" => "delta", "upsert" => [%{"id" => tags.line_id, "amount" => &1}]}

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               update(db, domain, %{"note" => "new", "lines" => given.(-1)})

      assert stored(db) == before
      assert {:ok, _} = update(db, domain, %{"note" => "new", "lines" => given.(2)})
    end
  end

  for operations <- @applying, id <- @ids do
    @tag operations: operations, id: id
    test "collection rule for #{inspect(operations)} holds an upsert of its parent #{id}",
         %{db: db} = tags do
      domain = orders(rules: count("lines", %{max: 2}, tags.operations))
      before = stored(db)

      create = fn ids ->
        lines = for id <- ids, do: %{"id" => id, "amount" => 1}
        lines = %{"mode" => "delta", "create" => lines}
        upsert(db, domain, %{"id" => tags.id, "amount" => 1, "lines" => lines})
      end

      assert {:error, %{details: %{code: :data_rule_failed}}} = create.([11, 12, 13])
      assert stored(db) == before
      assert {:ok, _} = create.([11])
    end

    @tag operations: operations, id: id
    test "collection rule for #{inspect(operations)} holds the omitted lines of parent #{id}",
         %{db: db} = tags do
      domain = orders(rules: count("lines", %{min: 2}, tags.operations))
      before = stored(db)

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               upsert(db, domain, %{"id" => tags.id, "amount" => 1})

      assert stored(db) == before
    end
  end

  for operations <- @applying, line <- [9, 1] do
    @tag operations: operations, line_id: line
    test "collection rule of a child for #{inspect(operations)} holds an upsert of line #{line}",
         %{db: db} = tags do
      domain = orders(lines: [parts: true, rules: count("parts", %{max: 1}, tags.operations)])
      before = stored(db)

      given = fn ids ->
        parts = %{"mode" => "delta", "create" => for(id <- ids, do: %{"id" => id})}
        line = %{"id" => tags.line_id, "amount" => 1, "parts" => parts}
        lines = %{"mode" => "delta", "upsert" => [line]}
        update(db, domain, %{"note" => "new", "lines" => lines})
      end

      assert {:error, %{details: %{code: :data_rule_failed}}} = given.([11, 12])
      assert stored(db) == before
      assert {:ok, _} = given.(if(tags.line_id == 9, do: [11], else: []))
    end
  end

  test "a collection rule for a delete only does not hold an upsert", %{db: db} do
    domain = orders(rules: count("lines", %{min: 2}, ["delete"]))
    for id <- @ids, do: assert({:ok, _} = upsert(db, domain, %{"id" => id, "amount" => 1}))
  end

  test "a preview answers by the same rules", %{db: db} do
    for operation <- ["insert", "update"], id <- @ids do
      domain = orders(rules: rule("candidate", [operation]))

      assert {:error, %{details: %{code: :data_rule_failed}}} =
               domain
               |> SelectoUpdato.new()
               |> SelectoUpdato.upsert(%{id: id, amount: -1})
               |> SelectoUpdato.preview(engine(domain, db))
    end
  end

  defp upsert(db, domain, attrs) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(attrs)
    |> SelectoUpdato.execute(engine(domain, db))
  end

  defp update(db, domain, changes) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(changes)
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(engine(domain, db))
  end

  defp batch(db, domain, rows) do
    operations =
      for {row, index} <- Enum.with_index(rows) do
        {:"row#{index}", domain |> SelectoUpdato.new() |> SelectoUpdato.upsert(row)}
      end

    SelectoUpdato.Multi.run(%SelectoUpdato.Multi{operations: operations}, engine(domain, db), [])
  end

  defp engine(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp stored(db) do
    for table <- ~w(orders lines parts), do: sql(db, "SELECT * FROM #{table} ORDER BY id")
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp rule(scope, operations),
    do: rules(scope, "amount", operations, %{op: "number.gt", bound: "0"})

  defp count(relationship, bounds, operations),
    do: rules("candidate", relationship, operations, Map.put(bounds, :op, "collection.count"))

  defp trimmed(scope, operations) do
    scope
    |> rules("note", operations, %{op: "value.eq", value: "kept"})
    |> Map.put(:normalizers, %{
      trim: %{version: 1, steps: [%{op: "text.trim", profile: "ascii_whitespace_v1"}]}
    })
    |> put_in([:bindings, :positive, :normalizer], %{id: :trim, version: 1})
  end

  defp rules(scope, path, operations, test) do
    %{
      schema: "selecto.data_rules.v1",
      normalizers: %{},
      definitions: %{positive: %{version: 1, test: test}},
      bindings: %{
        positive: %{
          subject: %{scope: scope, path: [path]},
          operations: operations,
          rule: %{id: :positive, version: 1}
        }
      }
    }
  end

  defp orders(opts) do
    "orders"
    |> domain([amount: :integer, note: :string], opts)
    |> put_in([:writes, :relationships], %{lines: lines(opts[:lines] || [])})
  end

  defp tenant_orders(opts) do
    columns = [amount: :integer, note: :string, tenant_id: :integer, customer_id: :integer]

    "orders"
    |> domain(columns, opts)
    |> put_in([:source, :tenant_field], :tenant_id)
    |> put_in([:source, :associations], %{
      customer: %{
        field: :customer,
        queryable: :customers,
        owner_key: :customer_id,
        related_key: :id
      }
    })
    |> Map.put(:schemas, %{
      customers: %{
        source_table: "customers",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id],
        redact_fields: [],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
        associations: %{}
      }
    })
    |> put_in([:writes, :operations, :upsert, :conflict_targets], [[:tenant_id, :id]])
    |> put_in([:writes, :fields, :tenant_id], %{insertable: true, updatable: false})
    |> put_in([:writes, :constraints], %{
      foreign_keys: %{
        customer_id: %{
          source: :input,
          references: %{relation: :customers, field: :id, tenant_field: :tenant_id}
        }
      }
    })
  end

  defp tenant_upsert(db, domain, tenant, attrs) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(attrs)
    |> SelectoUpdato.execute(domain |> engine(db) |> Selecto.with_tenant(tenant))
  end

  defp lines(opts) do
    lines = domain("lines", [order_id: :integer, amount: :integer, note: :string], opts)

    lines =
      if opts[:parts] do
        parts = domain("parts", [line_id: :integer, amount: :integer, note: :string], [])
        put_in(lines, [:writes, :relationships], %{parts: owned(parts, :line_id)})
      else
        lines
      end

    owned(lines, :order_id)
  end

  defp owned(domain, key) do
    %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete, :upsert],
      domain: domain,
      child_key: key,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: true,
      write: %{modes: [:full_set, :delta], create: true, update: true, delete: true}
    }
  end

  defp domain(table, columns, opts) do
    columns = [{:id, :integer} | columns]

    domain = %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:id]]}
        },
        fields:
          Map.new(columns, fn {name, _type} ->
            {name, %{insertable: true, updatable: name != :id}}
          end)
      }
    }

    if opts[:rules], do: Map.put(domain, :rules, opts[:rules]), else: domain
  end
end
