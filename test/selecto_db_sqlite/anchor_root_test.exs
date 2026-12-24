defmodule SelectoDBSQLite.AnchorRootTest do
  use ExUnit.Case, async: false

  alias Selecto.Error
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Exqlite.Sqlite3.close(connection) end)

    execute!(connection, "PRAGMA foreign_keys = ON")

    execute!(connection, """
    CREATE TABLE anchor_orders (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      tenant_id INTEGER NOT NULL,
      status TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1,
      update_count INTEGER NOT NULL DEFAULT 0
    )
    """)

    execute!(connection, """
    CREATE TABLE anchor_order_updates (
      order_id INTEGER NOT NULL
    )
    """)

    execute!(connection, """
    CREATE TABLE anchor_items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      tenant_id INTEGER NOT NULL,
      order_id INTEGER NOT NULL REFERENCES anchor_orders(id),
      sku TEXT NOT NULL,
      quantity INTEGER NOT NULL
    )
    """)

    execute!(connection, """
    CREATE TABLE anchor_audit (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      tenant_id INTEGER NOT NULL,
      note TEXT NOT NULL
    )
    """)

    %{connection: connection}
  end

  defp execute!(connection, sql, params \\ []) do
    assert {:ok, result} = Adapter.execute(connection, sql, params, [])
    result
  end

  defp order_domain(opts \\ []) do
    row_revision = Keyword.get(opts, :row_revision)

    item_domain = %{
      name: "anchor_items",
      source: %{
        source_table: "anchor_items",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :order_id, :sku, :quantity],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          order_id: %{type: :integer},
          sku: %{type: :string},
          quantity: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          sku: %{insertable: true, updatable: true, required_on: [:insert]},
          quantity: %{insertable: true, updatable: true, required_on: [:insert]},
          order_id: %{insertable: true, updatable: false},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        }
      }
    }

    writes =
      %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          status: %{insertable: true, updatable: true},
          version: %{insertable: true, updatable: true},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        },
        relationships: %{
          items: %{
            writable: true,
            cardinality: :many,
            ownership: :composition,
            domain: item_domain,
            parent_key: :id,
            child_key: :order_id,
            identity_fields: [:id],
            allowed_ops: [:insert, :update, :delete],
            write: %{modes: [:delta, :append_only]}
          }
        }
      }
      |> then(fn w ->
        if row_revision, do: Map.put(w, :row_revision, row_revision), else: w
      end)

    %{
      name: "anchor_orders",
      source: %{
        source_table: "anchor_orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :status, :version],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          status: %{type: :string},
          version: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: writes
    }
  end

  defp audit_domain do
    %{
      name: "anchor_audit",
      source: %{
        source_table: "anchor_audit",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :note],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          note: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all}
        },
        fields: %{
          note: %{insertable: true, required_on: [:insert]},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        }
      }
    }
  end

  test "executes child-only anchor update on SQLite without updating parent", %{
    connection: connection
  } do
    %{rows: [[order_id]]} =
      execute!(
        connection,
        "INSERT INTO anchor_orders (tenant_id, status, version) VALUES (?, ?, ?) RETURNING id",
        [7, "open", 1]
      )

    %{rows: [[item1_id]]} =
      execute!(
        connection,
        "INSERT INTO anchor_items (tenant_id, order_id, sku, quantity) VALUES (?, ?, ?, ?) RETURNING id",
        [7, order_id, "SKU-A", 1]
      )

    %{rows: [[item2_id]]} =
      execute!(
        connection,
        "INSERT INTO anchor_items (tenant_id, order_id, sku, quantity) VALUES (?, ?, ?, ?) RETURNING id",
        [7, order_id, "SKU-B", 2]
      )

    {:ok, engine} = Selecto.configure(order_domain(), connection, adapter: Adapter)
    engine = Selecto.with_tenant(engine, %{tenant_id: 7})

    op =
      SelectoUpdato.new(engine)
      |> SelectoUpdato.filter({:id, order_id})
      |> SelectoUpdato.anchor(%{
        items: %{
          create: [%{sku: "SKU-C", quantity: 4}],
          update: [%{id: item1_id, quantity: 9}],
          delete: [%{id: item2_id}]
        }
      })

    assert {:ok, preview} = SelectoUpdato.preview(op)
    assert [anchor_stmt | child_stmts] = preview.statements
    assert anchor_stmt.text =~ ~r/\ASELECT \* FROM "anchor_orders" WHERE /
    refute Enum.any?(preview.statements, &(&1.text =~ ~r/\AUPDATE "anchor_orders"/))
    assert length(child_stmts) == 3

    # Explicit returning list projects only the requested columns
    assert {:ok, narrow_preview} = op |> SelectoUpdato.returning([:id]) |> SelectoUpdato.preview()
    assert [narrow_anchor | _] = narrow_preview.statements
    assert narrow_anchor.text =~ ~r/\ASELECT "id" FROM "anchor_orders" WHERE /

    assert {:ok, result} = SelectoUpdato.execute(op)
    assert result.affected_rows == 3

    assert %{rows: [["open", 1]]} =
             execute!(
               connection,
               "SELECT status, version FROM anchor_orders WHERE id = ?",
               [order_id]
             )

    assert %{rows: [["SKU-A", 9], ["SKU-C", 4]]} =
             execute!(
               connection,
               "SELECT sku, quantity FROM anchor_items WHERE order_id = ? ORDER BY sku",
               [order_id]
             )
  end

  test "enforces row_revision and tenant isolation on SQLite anchor roots", %{
    connection: connection
  } do
    %{rows: [[order_id]]} =
      execute!(
        connection,
        "INSERT INTO anchor_orders (tenant_id, status, version) VALUES (?, ?, ?) RETURNING id",
        [7, "open", 1]
      )

    domain = order_domain(row_revision: %{column: :version, required: true})

    {:ok, engine_t7} = Selecto.configure(domain, connection, adapter: Adapter)
    engine_t7 = Selecto.with_tenant(engine_t7, %{tenant_id: 7})

    {:ok, engine_t9} = Selecto.configure(domain, connection, adapter: Adapter)
    engine_t9 = Selecto.with_tenant(engine_t9, %{tenant_id: 9})

    assert {:ok, {_rows, _cols, _aliases}, %{row_revisions: [token]}} =
             engine_t7
             |> Selecto.select(["id", "status"])
             |> Selecto.filter([{"id", order_id}])
             |> Selecto.execute_with_metadata()

    op_valid =
      SelectoUpdato.new(engine_t7)
      |> SelectoUpdato.filter({:id, order_id})
      |> SelectoUpdato.row_revision(token)
      |> SelectoUpdato.anchor(%{items: %{create: [%{sku: "OK-REV", quantity: 3}]}})

    assert {:ok, _} = SelectoUpdato.execute(op_valid)

    execute!(connection, "UPDATE anchor_orders SET version = 2 WHERE id = ?", [order_id])

    op_stale =
      SelectoUpdato.new(engine_t7)
      |> SelectoUpdato.filter({:id, order_id})
      |> SelectoUpdato.row_revision(token)
      |> SelectoUpdato.anchor(%{items: %{create: [%{sku: "STALE-REV", quantity: 1}]}})

    assert {:error, %Error{code: :stale_revision}} = SelectoUpdato.execute(op_stale)

    op_cross =
      SelectoUpdato.new(engine_t9)
      |> SelectoUpdato.filter({:id, order_id})
      |> SelectoUpdato.row_revision(token)
      |> SelectoUpdato.anchor(%{items: %{create: [%{sku: "CROSS", quantity: 1}]}})

    assert {:error, %Error{code: :stale_revision}} = SelectoUpdato.execute(op_cross)

    assert %{rows: [["OK-REV", 3]]} =
             execute!(
               connection,
               "SELECT sku, quantity FROM anchor_items WHERE order_id = ?",
               [order_id]
             )
  end

  test "Selecto.join_transaction/2 commits and rolls back both domains atomically on SQLite", %{
    connection: connection
  } do
    {:ok, orders_engine} = Selecto.configure(order_domain(), connection, adapter: Adapter)
    orders_engine = Selecto.with_tenant(orders_engine, %{tenant_id: 7})

    {:ok, audit_engine} = Selecto.configure(audit_domain(), connection, adapter: Adapter)
    audit_engine = Selecto.with_tenant(audit_engine, %{tenant_id: 7})

    assert {:ok, :committed} =
             Selecto.transaction(orders_engine, fn tx_orders ->
               tx_audit = Selecto.join_transaction!(audit_engine, tx_orders)

               assert {:ok, _} =
                        SelectoUpdato.new(tx_orders)
                        |> SelectoUpdato.insert(%{status: "committed"})
                        |> SelectoUpdato.execute()

               assert {:ok, _} =
                        SelectoUpdato.new(tx_audit)
                        |> SelectoUpdato.insert(%{note: "joined-ok"})
                        |> SelectoUpdato.execute()

               :committed
             end)

    assert %{rows: [[1]]} = execute!(connection, "SELECT count(*) FROM anchor_orders")
    assert %{rows: [[1]]} = execute!(connection, "SELECT count(*) FROM anchor_audit")

    assert {:error, %Error{}} =
             Selecto.transaction(orders_engine, fn tx_orders ->
               tx_audit = Selecto.join_transaction!(audit_engine, tx_orders)

               assert {:ok, _} =
                        SelectoUpdato.new(tx_orders)
                        |> SelectoUpdato.insert(%{status: "should-rollback"})
                        |> SelectoUpdato.execute()

               _ =
                 SelectoUpdato.new(tx_audit)
                 |> SelectoUpdato.insert(%{})
                 |> SelectoUpdato.execute()

               :ignored
             end)

    assert %{rows: [[1]]} = execute!(connection, "SELECT count(*) FROM anchor_orders")
    assert %{rows: [[1]]} = execute!(connection, "SELECT count(*) FROM anchor_audit")
  end
end
