defmodule SelectoDBSQLite.UpsertNormalizerTest do
  @moduledoc """
  An upsert finds its row by the submitted key. A normalizer may not lead the write to
  another row, or check a value that the upsert does not store.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")

    sql(
      db,
      "CREATE TABLE orders (id INTEGER PRIMARY KEY, code TEXT UNIQUE, amount INTEGER, note TEXT)"
    )

    sql(db, """
    CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, code TEXT UNIQUE,
      amount INTEGER, note TEXT)
    """)

    # Two rows whose keys differ only in what the normalizer takes away.
    sql(db, "INSERT INTO orders VALUES (1, ' a', -5, 'old'), (2, 'a', 5, ' old')")
    sql(db, "INSERT INTO lines VALUES (1, 1, ' a', -5, 'old'), (2, 1, 'a', 5, ' old')")
    %{db: db}
  end

  @pending :required_data_rule_pending

  for scope <- ["input", "candidate"], way <- [:nested, :child] do
    @tag scope: scope, way: way
    test "a changed key leads no #{way} upsert to another row (#{scope})", %{db: db} = tags do
      before = stored(db)

      # Row 1 has the submitted key and breaks the rule, row 2 has the normalized key.
      for attrs <- [%{note: "new"}, %{note: "new", amount: 3}], code <- [" a", "  a"] do
        attrs = Map.merge(attrs, %{id: 9, code: code})
        assert {:error, _} = put(db, tags.way, [trim("code", tags.scope), positive()], attrs)
        assert stored(db) == before
      end
    end

    @tag scope: scope, way: way
    test "a new row of a #{way} upsert is stored by its changed key (#{scope})",
         %{db: db} = tags do
      attrs = %{id: 9, code: " b", note: "new", amount: 3}
      assert {:ok, _} = put(db, tags.way, [trim("code", tags.scope), positive()], attrs)
      table = if tags.way == :child, do: "lines", else: "orders"
      assert [["b", 3]] = sql(db, "SELECT code, amount FROM #{table} WHERE id = 9")
    end
  end

  test "a stored child whose key the input rules change is refused as not checkable", %{db: db} do
    for attrs <- [%{note: "new"}, %{note: "new", amount: 3}] do
      attrs = Map.merge(attrs, %{id: 9, code: " a"})

      assert {:error, %{details: %{code: @pending}}} =
               put(db, :child, [trim("code", "input"), positive()], attrs)
    end
  end

  test "a key that the upsert may update is not changed by a rule either", %{db: db} do
    # With and without a row that has the normalized key.
    for _ <- 1..2 do
      before = stored(db)

      for scope <- ["input", "candidate"], way <- [:nested, :child] do
        # A nested parent is found by its normalized input.
        if {scope, way} != {"input", :nested} do
          attrs = %{id: 9, code: " a", note: "new", amount: 3}

          assert {:error, %{details: %{code: @pending}}} =
                   put(db, way, [trim("code", scope), positive()], attrs, :key)

          assert stored(db) == before
        end
      end

      sql(db, "DELETE FROM orders WHERE id = 2")
      sql(db, "DELETE FROM lines WHERE id = 2")
    end
  end

  test "a stored child whose key the rules leave alone is written", %{db: db} do
    attrs = %{id: 9, code: "a", amount: 3}
    assert {:ok, _} = put(db, :child, [trim("code", "input"), positive()], attrs)
    assert [[3]] = sql(db, "SELECT amount FROM lines WHERE id = 2")
  end

  test "a changed value that the upsert does not store is refused", %{db: db} do
    before = stored(db)

    # The note is submitted, or read from the stored row.
    for way <- [:root, :nested, :child], attrs <- [%{note: " x"}, %{amount: 3}] do
      attrs = Map.merge(attrs, %{id: 9, code: "a"})

      assert {:error, %{details: %{code: @pending}}} =
               put(db, way, [trim("note", "candidate")], attrs, false)

      assert stored(db) == before
    end
  end

  test "a new row stores the changed value of a field that is not updatable", %{db: db} do
    for {way, table} <- [nested: "orders", child: "lines"] do
      attrs = %{id: 9, code: "b", note: " x"}
      assert {:ok, _} = put(db, way, [trim("note", "candidate")], attrs, false)
      assert [["x"]] = sql(db, "SELECT note FROM #{table} WHERE id = 9")
      sql(db, "DELETE FROM lines WHERE id = 9")
    end
  end

  test "a changed value that is updatable is stored", %{db: db} do
    for {attrs, note} <- [{%{note: " x"}, "x"}, {%{amount: 3}, "old"}] do
      sql(db, "UPDATE lines SET note = ' old' WHERE id = 2")
      attrs = Map.merge(attrs, %{id: 9, code: "a"})
      assert {:ok, _} = put(db, :child, [trim("note", "candidate")], attrs)
      assert [[^note]] = sql(db, "SELECT note FROM lines WHERE id = 2")
    end
  end

  defp put(db, way, rules, attrs, updatable \\ true)

  defp put(db, :root, rules, attrs, updatable),
    do: "orders" |> domain(rules, updatable) |> upsert(attrs, db)

  defp put(db, :nested, rules, attrs, updatable) do
    "orders"
    |> domain(rules, updatable)
    |> with_lines(domain("lines", [], true))
    |> upsert(
      Map.put(attrs, :lines, %{"mode" => "delta", "create" => [%{"id" => 9, "code" => "z"}]}),
      db
    )
  end

  defp put(db, :child, rules, attrs, updatable) do
    domain = "orders" |> domain([], true) |> with_lines(domain("lines", rules, updatable))

    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{amount: 1, lines: %{"mode" => "delta", "upsert" => [attrs]}})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(Selecto.configure!(domain, db, adapter: Adapter))
  end

  defp upsert(domain, attrs, db) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(attrs)
    |> SelectoUpdato.execute(Selecto.configure!(domain, db, adapter: Adapter))
  end

  defp stored(db) do
    sql(db, "SELECT 'orders', id, code, amount, note FROM orders") ++
      sql(db, "SELECT 'lines', id, code, amount, note FROM lines")
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp trim(field, scope),
    do: {field, scope, %{op: "text.nonblank"}, %{id: :trim, version: 1}}

  defp positive, do: {"amount", "candidate", %{op: "number.gt", bound: "0"}, nil}

  defp with_lines(domain, lines) do
    put_in(domain, [:writes, :relationships], %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update, :delete, :upsert],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        strategy: :sync,
        identity_fields: [:id],
        write: %{modes: [:delta], create: true, update: true, delete: true}
      }
    })
  end

  defp domain(table, rules, updatable) do
    columns = [id: :integer, code: :string, amount: :integer, note: :string]
    columns = if table == "lines", do: [{:order_id, :integer} | columns], else: columns

    fixed =
      case updatable do
        true -> [:id, :code]
        false -> [:id, :code, :note]
        :key -> [:id]
      end

    %{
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
          upsert: %{enabled: true, conflict_targets: [[:code]]}
        },
        fields:
          Map.new(columns, fn {f, _} -> {f, %{insertable: true, updatable: f not in fixed}} end)
      },
      rules: %{
        schema: "selecto.data_rules.v1",
        normalizers: %{
          trim: %{version: 1, steps: [%{op: "text.trim", profile: "ascii_whitespace_v1"}]}
        },
        definitions:
          Map.new(rules, fn {field, _, test, _} -> {field, %{version: 1, test: test}} end),
        bindings:
          Map.new(rules, fn {field, scope, _, normalizer} ->
            binding = %{
              subject: %{scope: scope, path: [field]},
              operations: ["insert", "update"],
              rule: %{id: field, version: 1}
            }

            {field, if(normalizer, do: Map.put(binding, :normalizer, normalizer), else: binding)}
          end)
      }
    }
  end
end
