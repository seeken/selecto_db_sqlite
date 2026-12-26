defmodule SelectoDBSQLite.TimeTextTest do
  @moduledoc """
  A timestamp is the same time in every form that SQLite can hold as text, in
  filters, joins, orders, groups and writes.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # The same moment as an instant and, for `clock`, the digits that are written.
  @rows [
    {1, "2024-01-15 00:00:00", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 00:00:00]},
    {2, "2024-01-15T00:00:00", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 00:00:00]},
    {3, "2024-01-15T00:00:00.000000Z", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 00:00:00]},
    {4, "2024-01-15T00:00", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 00:00:00]},
    {5, "2024-01-15", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 00:00:00]},
    {6, "2024-01-15T02:00:00+02:00", ~U[2024-01-15 00:00:00Z], ~N[2024-01-15 02:00:00]},
    {7, "2024-01-14T19:00:00.250-05:00", ~U[2024-01-15 00:00:00.250Z],
     ~N[2024-01-14 19:00:00.250]},
    {8, "2024-01-15 00:00:00.25", ~U[2024-01-15 00:00:00.250Z], ~N[2024-01-15 00:00:00.250]},
    {9, "2024-01-14T23:59:59.999999Z", ~U[2024-01-14 23:59:59.999999Z],
     ~N[2024-01-14 23:59:59.999999]},
    {10, "2024-01-15T09:00:00", ~U[2024-01-15 09:00:00Z], ~N[2024-01-15 09:00:00]},
    {11, "2024-01-16 00:00:00Z", ~U[2024-01-16 00:00:00Z], ~N[2024-01-16 00:00:00]}
  ]
  @unreadable [{12, "soon"}, {13, "now"}, {14, nil}, {15, "2024-01-15 25:00:00"}]
  @midnight [1, 2, 3, 4, 5, 6]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    sql(connection, """
    CREATE TABLE events (id INTEGER PRIMARY KEY, at TEXT, clock TEXT, day_id TEXT,
      touched INTEGER DEFAULT 0)
    """)

    sql(connection, "CREATE TABLE days (id INTEGER PRIMARY KEY, at TEXT, clock TEXT)")
    sql(connection, "INSERT INTO days VALUES (1, '2024-01-15T00:00:00.000Z', '2024-01-15 00:00')")
    sql(connection, "CREATE INDEX events_at ON events (at)")
    sql(connection, "CREATE INDEX events_clock ON events (clock)")
    fill(connection)
    %{connection: connection, query: query(connection)}
  end

  describe "filters" do
    test "compare the time, whatever form is stored or bound", %{query: query} do
      for {field, column} <- [{"at", 2}, {"clock", 3}],
          bound <- bounds(),
          {operator, compare} <- operators() do
        expected =
          for row <- @rows, compare.(order(elem(row, column), bound)), do: elem(row, 0)

        # A time without a zone takes no text with an offset.
        text =
          if field == "clock",
            do: bound |> DateTime.to_naive() |> NaiveDateTime.to_iso8601(),
            else: DateTime.to_iso8601(bound)

        for value <- [bound, text, DateTime.to_naive(bound)] do
          filter = {field, {operator, value}}
          assert {filter, read(Selecto.filter(query, filter))} == {filter, expected}
        end
      end
    end

    test "on a time without a zone refuse a text with an offset", %{query: query} do
      for text <- ["2024-01-15T00:00:00Z", "2024-01-15T02:00:00+02:00"] do
        assert {:error, %Selecto.Error{details: %{reason: :invalid_filter_value}}} =
                 query
                 |> Selecto.filter({"clock", {:gt, text}})
                 |> Selecto.select(["id"])
                 |> Selecto.execute()
      end
    end

    test "take lists, ranges, periods and negations", %{query: query} do
      midnight = ~U[2024-01-15 00:00:00.000000Z]
      quarter = ~U[2024-01-15 00:00:00.250000Z]
      all = Enum.map(@rows, &elem(&1, 0))

      for {filter, expected} <- [
            {{"at", midnight}, @midnight},
            {{"at", [midnight, quarter]}, @midnight ++ [7, 8]},
            {{"at", {:not_in, [midnight, quarter]}}, [9, 10, 11]},
            {{:not, {"at", midnight}}, all -- @midnight},
            {{:not, {"at", {:lt, midnight}}}, all -- [9]},
            {{:not, {"at", [midnight]}}, all -- @midnight},
            {{"at", {:between, midnight, ~U[2024-01-15 09:00:00Z]}}, @midnight ++ [7, 8]},
            {{"at", {:on, "2024-01-15"}}, all -- [9, 11]},
            {{:or, [{"at", midnight}, {"id", 11}]}, @midnight ++ [11]}
          ] do
        assert {filter, read(Selecto.filter(query, filter))} == {filter, expected}
      end
    end

    test "hold for the host as for the caller", %{connection: connection} do
      filter = {"at", {:lte, ~U[2024-01-15 00:00:00.000000Z]}}

      for query <- [
            query(connection, %{required_filters: [filter]}),
            Selecto.Tenant.host_filter(query(connection), [filter])
          ] do
        assert read(query) == @midnight ++ [9]
      end
    end

    test "refuse text that is no time", %{query: query} do
      for field <- ["at", "clock"] do
        assert {:error, %Selecto.Error{}} =
                 query
                 |> Selecto.filter({field, {:lt, "soon"}})
                 |> Selecto.select(["id"])
                 |> Selecto.execute()
      end
    end

    test "still use the index of the column", %{connection: connection, query: query} do
      for {field, index} <- [{"at", "events_at"}, {"clock", "events_clock"}],
          operator <- [:eq, :gte, :lt] do
        {statement, params} =
          query
          |> Selecto.filter({field, {operator, ~U[2024-01-15 00:00:00Z]}})
          |> Selecto.select(["id"])
          |> Selecto.to_sql()

        plan = plan(connection, statement, params)
        assert plan =~ index
        assert plan =~ "SEARCH"
      end
    end
  end

  describe "two columns" do
    test "compare by time", %{connection: connection, query: query} do
      sql(connection, "UPDATE events SET day_id = '2024-01-15T00:00:00Z'")

      assert read(Selecto.filter(query, {"at", {:ref, "day_id"}})) == @midnight

      assert read(Selecto.filter(query, {"at", {:gt, {:ref, "day_id"}}})) == [7, 8, 10, 11]
    end

    test "join by time and use an index", %{connection: connection, query: query} do
      days = Selecto.select(days(connection), ["at", "id"])

      joined =
        Selecto.join_subquery(query, :day, days, type: :inner, on: [%{left: "at", right: "at"}])

      assert read(joined) == @midnight

      child = Selecto.filter(query, {"day.id", 1})
      assert read(child) == @midnight
      {statement, params} = child |> Selecto.select(["id"]) |> Selecto.to_sql()
      assert plan(connection, statement, params) =~ "SEARCH"
    end

    test "are looked up by time in a nested query", %{connection: connection, query: query} do
      days = Selecto.select(days(connection), ["at"])
      assert read(Selecto.filter(query, {"at", {:subquery, :in, days}})) == @midnight
    end
  end

  test "sorts by time", %{query: query} do
    timed = Selecto.filter(query, {"id", {:lte, 11}})
    expected = @rows |> Enum.sort_by(&{sortable(elem(&1, 2)), elem(&1, 0)}) |> ids()

    for order <- [["at", "id"], [{"at", :asc}, "id"]] do
      assert timed |> Selecto.order_by(order) |> rows(["id"]) |> List.flatten() == expected
      assert timed |> Selecto.order_by(order) |> rows(["id", "at"]) |> ids_of() == expected
    end

    descending =
      timed |> Selecto.order_by([{"at", :desc}, {"id", :desc}]) |> rows(["id"]) |> List.flatten()

    assert descending == Enum.reverse(expected)
  end

  test "groups by time and counts distinct times", %{query: query} do
    timed = Selecto.filter(query, {"id", {:lte, 11}})

    for group <- [["at"], [{:literal_position, 1}]] do
      groups =
        timed
        |> Selecto.group_by(group)
        |> Selecto.order_by(["at"])
        |> rows(["at", {:count, "*"}])

      assert Enum.map(groups, &List.last/1) == [1, 6, 2, 1, 1]
      assert [[_, 1], [text, 6] | _rest] = groups
      assert text in Enum.map(Enum.take(@rows, 6), &elem(&1, 1))
    end

    assert rows(timed, [{:count_distinct, "at"}]) == [[5]]
    assert rows(timed, [{:count_distinct, "clock"}]) == [[7]]
  end

  test "finds the least and greatest time as it is stored", %{query: query} do
    timed = Selecto.filter(query, {"id", {:lte, 9}})

    assert [["2024-01-14T23:59:59.999999Z", greatest]] = rows(timed, [{:min, "at"}, {:max, "at"}])
    assert greatest in ["2024-01-14T19:00:00.250-05:00", "2024-01-15 00:00:00.25"]

    assert rows(timed, [{:max, "at", {"id", {:lte, 9}}}]) == [[greatest]]
    assert rows(timed, [{:func, "max", ["at"]}]) == [[greatest]]
    assert rows(timed, [{:max, "clock"}]) == [["2024-01-15T02:00:00+02:00"]]
  end

  test "windows go by time", %{query: query} do
    timed = Selecto.filter(query, {"id", {:lte, 11}})

    ranked =
      timed
      |> Selecto.window_function(:dense_rank, [], over: [order_by: ["at"]], as: "place")
      |> Selecto.window_function(:max, ["at"], over: [partition_by: ["at"]], as: "last")
      |> Selecto.order_by(["id"])
      |> rows(["id"])

    assert Enum.map(ranked, &Enum.at(&1, 1)) == [2, 2, 2, 2, 2, 2, 3, 3, 1, 4, 5]
    assert Enum.all?(ranked, fn [_id, _place, last] -> is_binary(last) end)
  end

  describe "updates and deletes" do
    test "change the rows that the filter reads", %{connection: connection, query: query} do
      midnight = ~U[2024-01-15 00:00:00.000000Z]

      for field <- ["at", "clock"],
          filter <-
            [
              {field, midnight},
              {field, [midnight]},
              {:not, {field, midnight}},
              {:not, {field, {:gte, midnight}}},
              {field, {:between, midnight, ~U[2024-01-16 00:00:00Z]}}
            ] ++ for({operator, _} <- operators(), do: {field, {operator, midnight}}) do
        filtered = Selecto.filter(query, filter)
        shown = read(filtered)
        assert {filter, :update, updated(connection, filtered)} == {filter, :update, shown}
        assert {filter, :delete, deleted(connection, filtered)} == {filter, :delete, shown}
      end
    end
  end

  defp operators do
    [
      eq: &(&1 == :eq),
      ne: &(&1 != :eq),
      lt: &(&1 == :lt),
      lte: &(&1 != :gt),
      gt: &(&1 == :gt),
      gte: &(&1 != :lt)
    ]
  end

  defp bounds do
    [
      ~U[2024-01-15 00:00:00.000000Z],
      ~U[2024-01-15 00:00:00Z],
      ~U[2024-01-15 00:00:00.250000Z],
      ~U[2024-01-14 23:59:59.999999Z],
      ~U[2024-01-14 23:59:59.999Z],
      ~U[2024-01-15 02:00:00Z],
      ~U[2024-01-16 00:00:00Z]
    ]
  end

  defp order(%DateTime{} = time, bound), do: DateTime.compare(time, bound)

  defp order(%NaiveDateTime{} = time, bound),
    do: NaiveDateTime.compare(time, DateTime.to_naive(bound))

  defp sortable(time), do: DateTime.to_unix(time, :microsecond)
  defp ids(rows), do: Enum.map(rows, &elem(&1, 0))
  defp ids_of(rows), do: Enum.map(rows, &hd/1)

  defp read(query), do: query |> Selecto.order_by(["id"]) |> rows(["id"]) |> List.flatten()

  defp rows(query, selected) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(selected) |> Selecto.execute()

    rows
  end

  defp updated(connection, query) do
    write(connection, query, &SelectoUpdato.update(&1, %{touched: 1}))
    changed = sql(connection, "SELECT id FROM events WHERE touched = 1 ORDER BY id")
    sql(connection, "UPDATE events SET touched = 0")
    List.flatten(changed)
  end

  defp deleted(connection, query) do
    write(connection, query, &SelectoUpdato.delete/1)
    left = connection |> sql("SELECT id FROM events") |> List.flatten()
    sql(connection, "DELETE FROM events")
    fill(connection)
    Enum.to_list(1..15) -- left
  end

  defp write(connection, query, operation) do
    query.domain
    |> SelectoUpdato.new(adapter: Adapter, connection: connection)
    |> operation.()
    |> SelectoUpdato.enforce_query(query)
    |> SelectoUpdato.expected_cardinality(:many)
    |> SelectoUpdato.execute(query)
  end

  defp fill(connection) do
    texts = for {id, text, _instant, _clock} <- @rows, do: {id, text}

    for {id, text} <- texts ++ @unreadable,
        do:
          sql(connection, "INSERT INTO events (id, at, clock) VALUES (?, ?, ?)", [id, text, text])
  end

  defp plan(connection, statement, params) do
    connection
    |> sql("EXPLAIN QUERY PLAN " <> statement, params)
    |> Enum.map_join("\n", &List.last/1)
  end

  defp sql(connection, statement, params \\ []) do
    {:ok, %{rows: rows}} = Adapter.execute(connection, statement, params, [])
    rows
  end

  defp query(connection, extra \\ %{}) do
    %{
      name: "Events",
      source:
        source("events", %{
          id: %{type: :integer},
          at: %{type: :utc_datetime},
          clock: %{type: :naive_datetime},
          day_id: %{type: :utc_datetime},
          touched: %{type: :integer, write: %{updatable: true}}
        })
        |> Map.put(:associations, %{
          day: %{queryable: :days, field: :day, owner_key: :at, related_key: :at}
        }),
      schemas: %{
        days: source("days", %{id: %{type: :integer}, at: %{type: :utc_datetime}})
      },
      joins: %{day: %{type: :left, name: "Day"}},
      writes: %{
        operations: %{
          update: %{enabled: true, bulk: true},
          delete: %{enabled: true, bulk: true}
        }
      }
    }
    |> Map.merge(extra)
    |> Selecto.configure!(connection, adapter: Adapter)
  end

  defp days(connection) do
    Selecto.configure!(
      %{
        name: "Days",
        source: source("days", %{id: %{type: :integer}, at: %{type: :utc_datetime}}),
        schemas: %{},
        joins: %{}
      },
      connection,
      adapter: Adapter
    )
  end

  defp source(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }
  end
end
