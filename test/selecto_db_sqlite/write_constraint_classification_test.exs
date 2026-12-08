defmodule SelectoDBSQLite.WriteConstraintClassificationTest do
  use ExUnit.Case, async: false

  alias Selecto.Write
  alias Selecto.Write.{Command, Error, Graph}
  alias Selecto.Write.Graph.{Binding, Node, Row}
  alias SelectoDBSQLite.Adapter

  # Every constraint failure is classified the same way whether a scalar
  # command or a later row of a graph raises it, and a graph leaves no rows.

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)

    execute!(connection, "CREATE TABLE orders (id INTEGER PRIMARY KEY, reference TEXT NOT NULL)")
    execute!(connection, "CREATE TABLE tools (id INTEGER PRIMARY KEY)")
    execute!(connection, "INSERT INTO tools (id) VALUES (1)")

    execute!(connection, """
    CREATE TABLE steps (
      id INTEGER PRIMARY KEY,
      order_id INTEGER NOT NULL REFERENCES orders(id),
      position INTEGER NOT NULL,
      status TEXT NOT NULL CHECK (status IN ('open', 'done')),
      code TEXT UNIQUE,
      tool_id INTEGER REFERENCES tools(id)
    )
    """)

    on_exit(fn -> Exqlite.Sqlite3.close(connection) end)
    %{connection: connection, selecto: %Selecto{adapter: Adapter, connection: connection}}
  end

  @violations [
    {:check_violation, %{status: "bogus"}},
    {:not_null_violation, %{status: nil}},
    {:unique_violation, %{code: "same"}},
    {:foreign_key_violation, %{tool_id: 99}}
  ]

  for {category, _values} <- @violations do
    @category category

    test "a scalar insert classifies #{category}", %{connection: connection, selecto: selecto} do
      {_category, values} = List.keyfind(@violations, @category, 0)
      execute!(connection, "INSERT INTO orders (id, reference) VALUES (1, 'WO-1')")

      if @category == :unique_violation do
        assert {:ok, _} = Write.execute_unsafe(selecto, step(%{order_id: 1, code: "same"}))
      end

      assert {:error, %Error{type: :native_constraint_violation, details: details}} =
               Write.execute_unsafe(selecto, step(Map.put(values, :order_id, 1)))

      assert details.category == @category
      assert details.adapter == :sqlite
      assert details.write_stage == :execution_failed
      if @category == :check_violation, do: assert(details.column == nil)
    end

    test "a later graph child classifies #{category} and leaves no rows", %{
      connection: connection,
      selecto: selecto
    } do
      {_category, values} = List.keyfind(@violations, @category, 0)
      first = if @category == :unique_violation, do: %{code: "same"}, else: %{}

      assert {:error, %Error{type: :native_constraint_violation, details: details}} =
               Write.execute_unsafe(selecto, graph([first, Map.put(values, :position, 2)]))

      assert details.category == @category
      assert rows!(connection, "SELECT COUNT(*) FROM orders") == [[0]]
      assert rows!(connection, "SELECT COUNT(*) FROM steps") == [[0]]
    end
  end

  test "a bound value cannot change the classification", %{
    connection: connection,
    selecto: selecto
  } do
    execute!(connection, "INSERT INTO orders (id, reference) VALUES (1, 'WO-1')")
    fake = "CHECK constraint failed: status"
    assert {:ok, _} = Write.execute_unsafe(selecto, step(%{order_id: 1, code: fake}))

    assert {:error, %Error{details: %{category: :unique_violation}}} =
             Write.execute_unsafe(selecto, step(%{order_id: 1, code: fake}))

    assert {:error, %Error{details: %{category: :check_violation}}} =
             Write.execute_unsafe(selecto, step(%{order_id: 1, status: fake}))
  end

  defp step(values) do
    values = Map.merge(%{position: 1, status: "open"}, values)

    command!(%{
      operation: :insert,
      relation: :steps,
      assignments:
        Enum.map(values, fn {field, value} -> %{field: field, value: {:literal, value}} end),
      returning: [:id]
    })
  end

  defp graph(children) do
    root =
      command!(%{
        operation: :insert,
        relation: :orders,
        assignments: [%{field: :reference, value: {:literal, "WO-10"}}],
        returning: [:id]
      })

    rows =
      children
      |> Enum.with_index()
      |> Enum.map(fn {values, index} ->
        values = Map.merge(%{position: index + 1, status: "open"}, values)

        %Row{
          id: Integer.to_string(index),
          path: [:steps, index],
          command:
            command!(%{
              operation: :insert,
              relation: :steps,
              assignments:
                Enum.map(values, fn {field, value} ->
                  %{field: field, value: {:literal, value}}
                end),
              returning: [:id]
            }),
          bindings: [
            %Binding{field: :order_id, from_node: "root", from_row: "root", from_field: :id}
          ],
          metadata: %{semantic_operation: :create}
        }
      end)

    nodes = [
      %Node{
        id: "root",
        path: [],
        relation: :orders,
        strategy: :ordered,
        rows: [%Row{id: "root", path: [], command: root}]
      },
      %Node{
        id: "steps",
        path: [:steps],
        relation: :steps,
        strategy: :ordered,
        identity_fields: [:id],
        rows: rows
      }
    ]

    {:ok, graph} = Graph.new(nodes, {"root", "root"}, metadata: %{root_returning: [:id]})
    graph
  end

  defp command!(attrs) do
    {:ok, command} = Command.new(attrs)
    command
  end

  defp execute!(connection, sql), do: assert({:ok, _} = Adapter.execute(connection, sql, [], []))

  defp rows!(connection, sql) do
    assert {:ok, %{rows: rows}} = Adapter.execute(connection, sql, [], [])
    rows
  end
end
