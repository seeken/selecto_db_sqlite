defmodule SelectoDBSQLite.TimeTextValuesTest do
  @moduledoc """
  Set operations, `nullif`, a simple CASE and distinct aggregates compare the time
  that is stored, not its text. JSON aggregates of a select.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @midnight ~U[2024-01-15 00:00:00Z]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for statement <- [
          "CREATE TABLE events (id INTEGER PRIMARY KEY, at TEXT, due TEXT, clock TEXT, day TEXT, name TEXT, doc TEXT)",
          """
          INSERT INTO events VALUES
            (1, '2024-01-15 00:00:00', '2024-01-15T00:00:00Z', '2024-01-15 00:00:00', '2024-01-15', 'a', '{"x":1}'),
            (2, '2024-01-15T01:00:00.000+01:00', '2024-01-16T00:00:00Z', '2024-01-15T00:00', '2024-01-15', 'b', '[2]'),
            (3, '2024-01-15T00:00:00.500Z', NULL, '2024-01-15 00:00:00.5', '2024-01-15', 'c', NULL),
            (4, 'soon', 'soon', 'soon', NULL, 'd', NULL)
          """
        ],
        do: {:ok, _} = Adapter.execute(connection, statement, [], [])

    %{query: query(connection)}
  end

  describe "set operations" do
    test "compare whole rows by time and show the left text", %{query: query} do
      at = Selecto.select(query, ["at"])
      due = Selecto.select(query, ["due"])

      for {combined, expected} <- [
            {Selecto.union(at, due),
             [
               ["2024-01-15 00:00:00"],
               ["2024-01-15T00:00:00.500Z"],
               ["2024-01-16T00:00:00Z"],
               ["soon"],
               [nil]
             ]},
            {Selecto.intersect(at, due), [["2024-01-15 00:00:00"], ["soon"]]},
            {Selecto.except(at, due), [["2024-01-15T00:00:00.500Z"]]},
            {Selecto.except(due, at), [["2024-01-16T00:00:00Z"], [nil]]},
            {Selecto.union(Selecto.intersect(at, due), Selecto.except(at, due)),
             [["2024-01-15 00:00:00"], ["2024-01-15T00:00:00.500Z"], ["soon"]]}
          ] do
        assert {:ok, {rows, [_column], _aliases}} = Selecto.execute(combined)
        assert Enum.sort(rows) == Enum.sort(expected)
      end

      both = Selecto.select(query, ["at", "name"])
      assert {:ok, {rows, ["at", "name"], _}} = Selecto.execute(Selecto.union(both, both))
      assert length(rows) == 4

      filtered = Selecto.filter(both, {"name", "b"})
      renamed = Selecto.select(query, [Expr.as("due", "at"), {:literal, "b"}])
      renamed = Selecto.filter(renamed, {"name", "a"})
      assert {:ok, {[[_, "b"]], _, _}} = Selecto.execute(Selecto.intersect(filtered, renamed))
    end

    test "sort by time, with every direction and a limit", %{query: query} do
      at = query |> Selecto.select(["at", "id"]) |> Selecto.filter({"id", {:lte, 3}})
      due = query |> Selecto.select(["due", "id"]) |> Selecto.filter({"id", {:lte, 3}})

      for all? <- [true, false],
          {order, expected} <- [
            {[{"at", :asc}, {"id", :asc}], [1, 2, 3, 2, 3]},
            {[{"at", :desc}, {"id", :asc}], [3, 2, 3, 1, 2]},
            {[{"at", :desc_nulls_last}, {"id", :asc}], [2, 3, 1, 2, 3]},
            {[{"at", :asc_nulls_first}, {"id", :asc}], [3, 1, 2, 3, 2]}
          ] do
        combined = at |> Selecto.union(due, all: all?) |> Selecto.order_by(order)
        assert {:ok, {rows, _, _}} = Selecto.execute(combined)
        ids = Enum.map(rows, &List.last/1)
        # Row 1 has the same time in both columns.
        expected =
          if all?,
            do: Enum.flat_map(expected, &if(&1 == 1, do: [1, 1], else: [&1])),
            else: expected

        assert {order, all?, ids} == {order, all?, expected}

        assert {:ok, {[_, _], _, _}} = combined |> Selecto.limit(2) |> Selecto.execute()
      end
    end

    test "keep other columns as they were", %{query: query} do
      names = Selecto.select(query, ["name"])
      {statement, _params} = names |> Selecto.union(names) |> Selecto.to_sql()
      assert statement =~ "\nUNION\n"
      refute statement =~ "GROUP BY"
    end
  end

  test "nullif compares times", %{query: query} do
    for {selector, expected} <- [
          {{:nullif, ["at", "due"]},
           [nil, "2024-01-15T01:00:00.000+01:00", "2024-01-15T00:00:00.500Z", "soon"]},
          {{:nullif, ["at", {:literal, @midnight}]},
           [nil, nil, "2024-01-15T00:00:00.500Z", "soon"]},
          {{:nullif, ["at", {:literal, "2024-01-15T02:00:00+02:00"}]},
           [nil, nil, "2024-01-15T00:00:00.500Z", "soon"]},
          {{:nullif, ["clock", {:literal, ~N[2024-01-15 00:00:00]}]},
           [nil, nil, "2024-01-15 00:00:00.5", "soon"]},
          {{:nullif, ["clock", "day"]}, [nil, nil, "2024-01-15 00:00:00.5", "soon"]},
          {{:computed_value, ["nullif", ["field", "at"], ["field", "due"]]},
           [nil, "2024-01-15T01:00:00.000+01:00", "2024-01-15T00:00:00.500Z", "soon"]},
          {{:nullif, ["name", {:literal, "a"}]}, [nil, "b", "c", "d"]}
        ] do
      # A filter's parameters still follow those of the selected value.
      query = Selecto.filter(query, {"id", {:in, [1, 2, 3, 4]}})
      assert {selector, values(query, selector)} == {selector, expected}
    end

    assert {:error, %Selecto.Error{}} =
             query |> Selecto.select([{:nullif, ["at", {:literal, "soon"}]}]) |> Selecto.execute()
  end

  test "a simple CASE compares times", %{query: query} do
    for {column, value} <- [
          {"at", @midnight},
          {"at", "2024-01-15T02:00:00+02:00"},
          {"clock", ~N[2024-01-15 00:00:00]},
          {"clock", "2024-01-15 00:00:00.000"}
        ] do
      query =
        query
        |> Selecto.select(["id"])
        |> Selecto.case_select(column, [{value, "midnight"}], else: "other", as: "when")
        |> Selecto.filter({"id", {:lte, 4}})
        |> Selecto.order_by(["id"])

      assert {:ok, {rows, _, _}} = Selecto.execute(query)

      assert {value, rows} ==
               {value, [[1, "midnight"], [2, "midnight"], [3, "other"], [4, "other"]]}
    end
  end

  test "a distinct aggregate has each time once", %{query: query} do
    times = ["2024-01-15T00:00:00.5Z", "2024-01-15T00:00:00Z", "soon"]

    assert {:ok, {[[4, list]], _, _}} =
             query
             |> Selecto.select([{:count, "*"}])
             |> Selecto.array_select([{:array_agg, "at", as: "times", distinct: true}])
             |> Selecto.execute()

    assert list |> Jason.decode!() |> Enum.sort() == times

    [text] = values(query, {:func, "group_concat", ["DISTINCT", "at"]})
    assert text |> String.split(",") |> Enum.sort() == times

    [text] = values(query, {:func, "group_concat", ["DISTINCT", "clock"]})

    assert text |> String.split(",") |> Enum.sort() ==
             ["2024-01-15T00:00:00", "2024-01-15T00:00:00.5", "soon"]
  end

  describe "JSON aggregates" do
    test "are selected", %{query: query} do
      query = Selecto.filter(query, {"id", {:lte, 3}})

      for {selector, expected} <- [
            {{:json_agg, "name"}, ["a", "b", "c"]},
            {Expr.as(Expr.json_agg("name"), "names"), ["a", "b", "c"]},
            {{:json_agg, "doc"}, [%{"x" => 1}, [2], nil]},
            {{:json_object_agg, "name", "id"}, %{"a" => 1, "b" => 2, "c" => 3}},
            {Expr.json_object_agg("name", "doc"), %{"a" => %{"x" => 1}, "b" => [2], "c" => nil}}
          ] do
        assert [json] = values(query, selector)
        assert {selector, Jason.decode!(json)} == {selector, expected}
      end

      assert {:ok, {[[json]], ["o"], _}} =
               query
               |> Selecto.json_select([{:json_object_agg, "name", "doc", as: "o"}])
               |> Selecto.execute()

      assert Jason.decode!(json) == %{"a" => %{"x" => 1}, "b" => [2], "c" => nil}
    end

    test "refuse a hidden key and a hidden value", %{query: query} do
      for selector <- [
            {:json_agg, "secret"},
            {:json_object_agg, "name", "secret"},
            {:json_object_agg, "secret", "name"}
          ] do
        assert_raise ArgumentError, "Field 'secret' not found", fn ->
          Selecto.select(query, [selector])
        end
      end
    end
  end

  defp values(query, selector) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select([selector]) |> Selecto.execute()

    List.flatten(rows)
  end

  defp query(connection) do
    columns = %{
      id: %{type: :integer},
      at: %{type: :utc_datetime},
      due: %{type: :utc_datetime},
      clock: %{type: :naive_datetime},
      day: %{type: :date},
      name: %{type: :string},
      doc: %{type: :json},
      secret: %{type: :string}
    }

    Selecto.configure!(
      %{
        name: "Events",
        source: %{
          source_table: "events",
          primary_key: :id,
          fields: Map.keys(columns),
          redact_fields: [:secret],
          columns: columns,
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      },
      connection,
      adapter: Adapter
    )
  end
end
