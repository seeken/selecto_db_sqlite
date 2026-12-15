defmodule SelectoDBSQLite.ExactTenantCompareTest do
  use ExUnit.Case, async: false

  alias Selecto.Write.{Command, Error, Result}
  alias SelectoDBSQLite.Adapter

  # COLLATE NOCASE makes 'T1' = 't1' and COLLATE RTRIM makes 't1 ' = 't1'.
  # Tenant identity must not depend on either.
  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Exqlite.Sqlite3.close(connection) end)

    for collation <- ["NOCASE", "RTRIM"] do
      execute!(
        connection,
        "CREATE TABLE tasks_#{collation} (id INTEGER PRIMARY KEY, " <>
          "tenant_id TEXT COLLATE #{collation} NOT NULL, name TEXT, UNIQUE (tenant_id, name))"
      )

      execute!(
        connection,
        "INSERT INTO tasks_#{collation} VALUES (1, 't1', 'a'), (2, 'T1', 'b'), (3, 't1 ', 'c')"
      )
    end

    execute!(connection, "CREATE TABLE numbers (id INTEGER PRIMARY KEY, tenant_id INTEGER)")
    execute!(connection, "INSERT INTO numbers VALUES (1, 7), (2, 8)")
    %{connection: connection}
  end

  test "the adapter declares exact tenant comparison" do
    assert Adapter.supports?(:exact_tenant_compare)
  end

  test "a tenant read returns only that tenant's rows", %{connection: connection} do
    for table <- ["tasks_NOCASE", "tasks_RTRIM"],
        {tenant, id} <- [{"t1", 1}, {"T1", 2}, {"t1 ", 3}] do
      assert read_ids(connection, table, :string, tenant) == [[id]]
    end
  end

  test "undeclared and integer tenants stay numeric", %{connection: connection} do
    assert read_ids(connection, "numbers", :integer, 7) == [[1]]
    assert read_ids(connection, "numbers", :custom_key, 7) == [[1]]

    # An integer tenant id still finds a text column's digits, exactly.
    execute!(connection, "INSERT INTO tasks_RTRIM VALUES (4, '7', 'd'), (5, '7 ', 'e')")
    assert read_ids(connection, "tasks_RTRIM", :custom_key, 7) == [[4]]
  end

  test "updates and deletes touch only that tenant's row", %{connection: connection} do
    for table <- ["tasks_NOCASE", "tasks_RTRIM"] do
      scope = {:eq, {:field, :tenant_id}, {:literal, "t1"}}

      assert {:ok, %Result{affected_rows: 1}} =
               write(connection, %{
                 operation: :update,
                 relation: table,
                 assignments: [%{field: :name, value: {:literal, "mine"}}],
                 predicate: scope
               })

      assert {:ok, %Result{affected_rows: 1}} =
               write(connection, %{
                 operation: :delete,
                 relation: table,
                 predicate: {:in, {:field, :tenant_id}, [{:literal, "t1"}, {:literal, "zz"}]}
               })

      assert rows!(connection, "SELECT id, name FROM #{table} ORDER BY id") == [
               [2, "b"],
               [3, "c"]
             ]

      # <> is the negation of the exact equality.
      assert {:ok, %Result{affected_rows: 2}} =
               write(connection, %{
                 operation: :delete,
                 relation: table,
                 predicate: {:neq, {:field, :tenant_id}, {:literal, "t1"}},
                 expected_cardinality: :many
               })
    end
  end

  test "an upsert never updates the colliding row of another tenant", %{connection: connection} do
    upsert = fn tenant ->
      write(connection, %{
        operation: :upsert,
        relation: "tasks_NOCASE",
        assignments: [
          %{field: :tenant_id, value: {:literal, tenant}},
          %{field: :name, value: {:literal, "a"}}
        ],
        metadata: %{
          conflict_target: [:tenant_id, :name],
          declared_conflict_targets: [[:tenant_id, :name]],
          upsert_update_fields: [:name]
        }
      })
    end

    assert {:error, %Error{}} = upsert.("T1")

    assert rows!(connection, "SELECT tenant_id, name FROM tasks_NOCASE WHERE id = 1") ==
             [["t1", "a"]]

    assert {:ok, %Result{affected_rows: 1}} = upsert.("t1")
  end

  test "a foreign-key guard refuses the parent of a collation-equal tenant", %{
    connection: connection
  } do
    execute!(connection, "CREATE TABLE notes (id INTEGER PRIMARY KEY, task_id INTEGER)")

    insert = fn task_id ->
      write(connection, %{
        operation: :insert,
        relation: "notes",
        assignments: [%{field: :task_id, value: {:literal, task_id}}],
        metadata: %{
          foreign_key_guards: [
            %{
              field: :task_id,
              relation: "tasks_NOCASE",
              target_field: :id,
              tenant_field: :tenant_id,
              tenant_value: "t1"
            }
          ]
        }
      })
    end

    assert {:error, %Error{type: :cardinality_mismatch}} = insert.(2)
    assert {:ok, %Result{affected_rows: 1}} = insert.(1)
  end

  defp read_ids(connection, table, type, tenant) do
    domain = %{
      name: "Tasks",
      source: %{
        source_table: table,
        primary_key: :id,
        fields: [:id, :tenant_id],
        redact_fields: [],
        columns: %{id: %{type: :integer}, tenant_id: %{type: type}},
        associations: %{},
        tenant_field: :tenant_id
      },
      schemas: %{},
      joins: %{}
    }

    {sql, params} =
      domain
      |> Selecto.configure!(Selecto.Runtime.Context.new(Adapter, :compile_only), validate: false)
      |> Selecto.with_tenant(tenant)
      |> Selecto.select(["id"])
      |> Selecto.to_sql()

    assert {:ok, %{rows: rows}} = Adapter.execute(connection, sql, params, [])
    rows
  end

  defp write(connection, attrs) do
    metadata =
      Map.merge(
        %{tenant_fields: [:tenant_id], field_types: %{tenant_id: :string}},
        Map.get(attrs, :metadata, %{})
      )

    {:ok, command} = Command.new(Map.put(attrs, :metadata, metadata))
    Adapter.execute_write_unsafe(connection, command, [])
  end

  defp execute!(connection, sql), do: assert({:ok, _} = Adapter.execute(connection, sql, [], []))

  defp rows!(connection, sql) do
    assert {:ok, %{rows: rows}} = Adapter.execute(connection, sql, [], [])
    rows
  end
end
