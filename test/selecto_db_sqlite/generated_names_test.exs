defmodule SelectoDBSQLite.GeneratedNamesTest do
  @moduledoc """
  Columns and tables named with keywords, mixed case, spaces, quotes,
  non-ASCII, a leading digit and a trailing newline read and write the
  column or table they name.
  """
  use ExUnit.Case, async: false

  alias Selecto.Write.{Command, Result}
  alias SelectoDBSQLite.Adapter

  # Names the read builder accepts, and names it refuses before any SQL, as
  # it did before names were written bare.
  @readable ~w(user desc current_date value name MixedCase 1st plain_col Order) ++ ["with space"]
  @unreadable ["quo\"te", "näme", "nl\n"]
  @columns @readable ++ @unreadable

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(connection) end)
    %{connection: connection}
  end

  defp command!(attrs) do
    {:ok, command} = Command.new(attrs)
    command
  end

  defp rows!(connection, sql) do
    {:ok, result} = Adapter.execute(connection, sql, [], [])
    result.rows
  end

  defp quoted(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  defp domain(table, columns) do
    atoms = Enum.map(columns, &String.to_atom/1)

    %{
      name: "Generated names",
      source: %{
        source_table: table,
        primary_key: :id,
        fields: [:id | atoms],
        redact_fields: [],
        columns: Map.new([{:id, %{type: :integer}} | Enum.map(atoms, &{&1, %{type: :string}})]),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}, update: %{enabled: true}},
        fields:
          Map.new([
            {:id, %{insertable: true}}
            | Enum.map(atoms, &{&1, %{insertable: true, updatable: true}})
          ])
      }
    }
  end

  defp create!(connection, table, columns) do
    rows!(
      connection,
      "CREATE TABLE #{quoted(table)} (id integer PRIMARY KEY" <>
        Enum.map_join(columns, "", &(", " <> quoted(&1) <> " text")) <> ")"
    )
  end

  test "odd column names read and write the columns they name", %{connection: connection} do
    create!(connection, "generated_names", @columns)
    domain = domain("generated_names", @columns)
    engine = Selecto.configure!(domain, connection, adapter: Adapter)

    # The write compiler directly: this suite replaces SelectoUpdato's
    # governed entry point with a stand-in, so SelectoUpdato is not used here.
    insert =
      command!(%{
        operation: :insert,
        relation: :generated_names,
        assignments:
          [%{field: :id, value: {:literal, 1}}] ++
            Enum.map(@columns, &%{field: String.to_atom(&1), value: {:literal, "a " <> &1}})
      })

    assert {:ok, %Result{affected_rows: 1}} = Adapter.execute_write_unsafe(connection, insert, [])

    for column <- @columns do
      update =
        command!(%{
          operation: :update,
          relation: :generated_names,
          assignments: [%{field: String.to_atom(column), value: {:literal, "b " <> column}}],
          predicate:
            {:and,
             [
               {:eq, {:field, :id}, {:literal, 1}},
               {:eq, {:field, String.to_atom(column)}, {:literal, "a " <> column}}
             ]}
        })

      assert {:ok, %Result{affected_rows: 1}} =
               Adapter.execute_write_unsafe(connection, update, []),
             inspect(column)
    end

    [row] = rows!(connection, "SELECT * FROM generated_names")
    assert row == [1 | Enum.map(@columns, &("b " <> &1))]

    for column <- @readable do
      query =
        engine
        |> Selecto.select(["id", column])
        |> Selecto.filter([{column, "b " <> column}])
        |> Selecto.order_by([column])

      assert {:ok, {[[1, "b " <> ^column]], ["id", ^column], _}} = Selecto.execute(query),
             inspect(column)
    end

    for column <- @unreadable do
      assert_raise RuntimeError, ~r/Invalid Table\/Column\/Alias Name/, fn ->
        engine |> Selecto.select(["id", column]) |> Selecto.execute()
      end
    end
  end

  # Tables named with words PostgreSQL reserves; SQLite reads them as names.
  test "a table named with a keyword reads its own rows", %{connection: connection} do
    for table <- ["desc", "analyse", "window", "current_user", "lateral"] do
      create!(connection, table, ["label"])

      rows!(connection, "INSERT INTO #{quoted(table)} VALUES (7, '#{table}')")

      query =
        domain(table, ["label"])
        |> Selecto.configure!(connection, adapter: Adapter)
        |> Selecto.select(["id", "label"])
        |> Selecto.filter([{"id", 7}])

      assert {:ok, {[[7, ^table]], _, _}} = Selecto.execute(query), table
    end
  end
end
