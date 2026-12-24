defmodule SelectoDBSQLite.NativeExpressionsTest do
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE sales (id INTEGER PRIMARY KEY, doc TEXT)",
          "INSERT INTO sales VALUES (1, '{}')"
        ],
        do: {:ok, _result} = Adapter.execute(connection, sql, [], [])

    %{
      connection: connection,
      sales: Selecto.configure!(sales_domain(), connection, adapter: Adapter)
    }
  end

  defp dotted(path) do
    ["$." <> Enum.join(path, "."), "$" <> Enum.map_join(path, &step/1)]
  end

  defp step(key) when is_binary(key), do: "." <> key
  defp step(index), do: "[#{index}]"

  defp sales_domain do
    %{
      name: "Sales",
      source: %{
        source_table: "sales",
        primary_key: :id,
        fields: [:id, :doc],
        redact_fields: [],
        columns: %{id: %{type: :integer}, doc: %{type: :json}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  test "a number in a JSON path is an index or a key, whichever the value has", context do
    documents = [
      ~s({"a":5}),
      ~s({"a":"x"}),
      ~s({"a":true}),
      ~s({"a":null}),
      ~s({}),
      ~s({"a":{"b":1}}),
      ~s({"a":{"0":7,"1":[4]}}),
      ~s({"a":[9,[3,{"0":"x"}]]}),
      ~s({"a":[null]}),
      ~s([6,[7]])
    ]

    {:ok, _} =
      Adapter.execute(context.connection, "CREATE TABLE documents (id INT, doc TEXT)", [], [])

    for {document, id} <- Enum.with_index(documents, 1),
        do:
          {:ok, _} =
            Adapter.execute(
              context.connection,
              "INSERT INTO documents VALUES (?, ?)",
              [id, document],
              []
            )

    base =
      sales_domain()
      |> put_in([:source, :source_table], "documents")
      |> put_in([:source, :fields], [:id, :doc])
      |> Selecto.configure!(context.connection, adapter: Adapter)

    for {path, texts, ids} <- [
          {["a", 0], %{7 => "7", 8 => "9"}, [7, 8, 9]},
          {["a", 1, 0], %{7 => "4", 8 => "3"}, [7, 8]},
          {["a", 1, 1, 0], %{8 => "x"}, [8]},
          {["a", 2], %{}, []},
          {["a", "01", 0], %{8 => "3"}, [8]},
          {[0], %{10 => "6"}, [10]},
          {[1, 0], %{10 => "7"}, [10]}
        ],
        dotted <- dotted(path) do
      query =
        base
        |> Selecto.select([
          "id",
          {:computed_value, ["json_text", "doc", path]}
        ])
        |> Selecto.json_select({:json_extract_text, "doc", dotted, as: "text"})
        |> Selecto.order_by(["id"])

      assert for([id, text, _] <- rows(query), text, into: %{}, do: {id, text}) == texts
      assert for([id, _, text] <- rows(query), text, into: %{}, do: {id, text}) == texts

      exists = Selecto.filter(query, Expr.json_path_exists("doc", dotted))
      assert Enum.map(rows(exists), &hd/1) == ids
    end
  end

  test "a decimal can be selected as a literal", context do
    for literal <- [Decimal.new("1.50"), Expr.lit(Decimal.new("1.50"))] do
      query = context.sales |> Selecto.select([literal]) |> Selecto.filter({"id", 1})
      assert rows(query) == [[1.5]]
    end
  end

  test "an expression is compared with a decimal as a number", context do
    for sql <- [
          "CREATE TABLE lines (id INTEGER PRIMARY KEY, amount DECIMAL(10, 2))",
          "INSERT INTO lines VALUES (1, 5), (2, 4.5), (3, 4), (4, NULL)"
        ],
        do: {:ok, _result} = Adapter.execute(context.connection, sql, [], [])

    lines =
      sales_domain()
      |> put_in([:source, :source_table], "lines")
      |> put_in([:source, :fields], [:id, :amount, :net])
      |> put_in([:source, :columns], %{
        id: %{type: :integer},
        amount: %{type: :decimal},
        net: %{
          type: :decimal,
          computed: %{
            kind: :expression,
            expression: ["coalesce", ["field", "amount"], ["literal", 0, "decimal"]]
          }
        }
      })
      |> Selecto.configure!(context.connection, adapter: Adapter)

    value = Decimal.new("4.5")
    low = Decimal.new("4.2")
    high = Decimal.new("5")

    comparisons = [
      {{:lt, value}, [3, 4]},
      {{:lte, value}, [2, 3, 4]},
      {{:gt, value}, [1]},
      {{:gte, value}, [1, 2]},
      {{:eq, value}, [2]},
      {{:ne, value}, [1, 3, 4]},
      {{"<", value}, [3, 4]},
      {value, [2]},
      {{:between, low, high}, [1, 2]},
      {{:between, [low, high]}, [1, 2]},
      {{:in, [value, high]}, [1, 2]},
      {{:not_in, [value, high]}, [3, 4]},
      {[value, high], [1, 2]}
    ]

    for expression <- [
          Expr.coalesce(["amount", {:literal, 0}]),
          {:computed_value, ["coalesce", ["field", "amount"], ["literal", 0, "decimal"]]},
          # The same expression as a field of the domain.
          "net"
        ],
        {comparison, expected} <- comparisons,
        {filter, ids} <- [
          {{expression, comparison}, expected},
          {{:not, {expression, comparison}}, [1, 2, 3, 4] -- expected}
        ] do
      query =
        lines |> Selecto.select(["id"]) |> Selecto.filter(filter) |> Selecto.order_by(["id"])

      assert {filter, rows(query)} == {filter, Enum.map(ids, &[&1])}
    end

    typed = {:computed_value, ["cast", ["field", "amount"], "decimal"]}
    query = lines |> Selecto.select(["id"]) |> Selecto.filter({typed, {:lt, "4.5"}})
    assert rows(query) == [[3]]

    for filter <- [{"net", {:lt, "4.5"}}, {"net", {:in, ["4", "0"]}}] do
      query =
        lines |> Selecto.select(["id"]) |> Selecto.filter(filter) |> Selecto.order_by(["id"])

      assert {filter, rows(query)} == {filter, [[3], [4]]}
    end

    for {comparison, ids} <- [
          {{:<, value}, [3]},
          {{:>=, value}, [1, 2]},
          {value, [2]},
          {{:between, low, high}, [1, 2]},
          {{:in, [value, high]}, [1, 2]}
        ] do
      query =
        lines
        |> Selecto.select(["id"])
        |> Selecto.window_function(:max, ["amount"], over: [partition_by: ["id"]], as: "most")
        |> Selecto.qualify({"most", comparison})
        |> Selecto.order_by(["id"])

      assert {comparison, query |> rows() |> Enum.map(&hd/1)} == {comparison, ids}
    end
  end

  test "greatest and least are the scalar max and min, also in a group", context do
    expressions = [
      Expr.greatest([{:literal, 2}, {:literal, 7}, {:literal, 5}]),
      Expr.least([{:literal, 2}, {:literal, 7}, {:literal, 5}]),
      Expr.greatest([{:literal, 3}])
    ]

    query = context.sales |> Selecto.select(expressions) |> Selecto.filter({"id", 1})
    assert rows(query) == [[7, 2, 3]]
    assert rows(Selecto.group_by(query, expressions)) == [[7, 2, 3]]

    # Text alone could only be compared as text.
    untyped = Expr.least({:literal, "2026-01-12"}, {:literal, "2026-01-11 10:00:00"})

    assert {:error, %Selecto.Error{message: message}} =
             context.sales |> Selecto.select([untyped]) |> Selecto.execute()

    assert message =~ "~N"
  end

  test "a cast to a date leaves out the time", context do
    for sql <- [
          "CREATE TABLE visits (id INTEGER PRIMARY KEY, at TEXT, day TEXT, note TEXT)",
          "INSERT INTO visits VALUES " <>
            "(1, '2024-02-12T21:30:00', '2024-02-12', '2024-02-12')," <>
            "(2, '2024-02-12 09:00:00.5', '2024-02-13', 'now')," <>
            "(3, '2024-02-13 00:00:00', NULL, '2460000')," <>
            "(4, NULL, '2024-02-14', '')"
        ],
        do: {:ok, _result} = Adapter.execute(context.connection, sql, [], [])

    types = [id: :integer, at: :naive_datetime, day: :date, note: :string]

    date =
      &%{type: :date, computed: %{kind: :expression, expression: ["cast", ["field", &1], "date"]}}

    columns = types |> Map.new(fn {name, type} -> {name, %{type: type}} end)

    columns =
      Map.merge(columns, %{on_at: date.("at"), on_day: date.("day"), on_note: date.("note")})

    source = %{
      source_table: "visits",
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }

    visits =
      Selecto.configure!(
        %{name: "Visits", source: source, schemas: %{}, joins: %{}},
        context.connection,
        adapter: Adapter
      )

    query = Selecto.select(visits, ["id", "on_at", "on_day", "on_note"])

    assert rows(Selecto.order_by(query, ["id"])) == [
             [1, "2024-02-12", "2024-02-12", "2024-02-12"],
             [2, "2024-02-12", "2024-02-13", nil],
             [3, "2024-02-13", nil, nil],
             [4, nil, "2024-02-14", nil]
           ]

    grouped = visits |> Selecto.select(["on_at", {:count, "*"}]) |> Selecto.group_by(["on_at"])
    assert Enum.sort(rows(grouped)) == [[nil, 1], ["2024-02-12", 2], ["2024-02-13", 1]]
    same_day = visits |> Selecto.select(["id"]) |> Selecto.filter({"on_at", ~D[2024-02-12]})
    assert Enum.sort(rows(same_day)) == [[1], [2]]
  end

  test "greatest and least compare a naive datetime as it is stored", context do
    for sql <- [
          "CREATE TABLE moments (id INTEGER PRIMARY KEY, at TEXT)",
          "INSERT INTO moments VALUES (1, '2026-01-12T00:00:00')"
        ],
        do: {:ok, _result} = Adapter.execute(context.connection, sql, [], [])

    domain = %{
      name: "Moments",
      source: %{
        source_table: "moments",
        primary_key: :id,
        fields: [:id, :at],
        redact_fields: [],
        columns: %{id: %{type: :integer}, at: %{type: :naive_datetime}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    moments = Selecto.configure!(domain, context.connection, adapter: Adapter)

    for later <- ["2026-01-12 05:00:00", ~N[2026-01-12 05:00:00]],
        earlier <- ["2026-01-11", ~D[2026-01-11]] do
      query =
        Selecto.select(moments, [
          Expr.greatest(["at", Expr.lit(later)]),
          Expr.least(["at", Expr.lit(earlier)])
        ])

      assert {later, earlier, rows(query)} ==
               {later, earlier, [["2026-01-12T05:00:00", "2026-01-11T00:00:00"]]}
    end

    # Beside an expression of the column too; text with an offset by its UTC time.
    nested =
      Expr.greatest([
        Expr.least(["at", Expr.lit("2026-01-13 00:00:00")]),
        Expr.lit("2026-01-12 05:00:00")
      ])

    offset = Expr.greatest(["at", Expr.lit("2026-01-12T05:00:00+09:00")])
    query = Selecto.select(moments, [nested, offset])
    assert rows(query) == [["2026-01-12T05:00:00", "2026-01-12T00:00:00"]]

    assert {:error, %Selecto.Error{}} =
             moments
             |> Selecto.select([Expr.greatest(["at", Expr.lit("noon")])])
             |> Selecto.execute()

    # nullif, coalesce and a simple case compare and give the stored form too.
    {:ok, _result} =
      Adapter.execute(context.connection, "INSERT INTO moments VALUES (2, NULL)", [], [])

    at = "2026-01-12 00:00:00"

    query =
      moments
      |> Selecto.select([
        "id",
        Expr.nullif("at", Expr.lit(at)),
        Expr.coalesce(["at", Expr.lit("2026-01-12 05:00:00")])
      ])
      |> Selecto.case_select("at", [{at, "midnight"}], else: "other", as: "kind")
      |> Selecto.order_by(["id"])

    assert rows(query) == [
             [1, nil, "2026-01-12T00:00:00", "midnight"],
             [2, nil, "2026-01-12T05:00:00", "other"]
           ]
  end

  test "a literal keeps its type in computed values", context do
    text = {:literal, "00701"}

    expressions = [
      Expr.cast(text, :string),
      Expr.cast(Expr.coalesce([Expr.nullif(text, text), text]), :string),
      Expr.cast(Expr.nullif(text, {:literal, "701"}), :string),
      Expr.cast(text, :integer),
      Expr.cast(Expr.nullif({:literal, Decimal.new("1.50")}, {:literal, 2.5}), :decimal),
      Expr.cast({:literal, "2026-03-08"}, :date)
    ]

    query = context.sales |> Selecto.select(expressions) |> Selecto.filter({"id", 1})

    assert [["00701", "00701", "00701", 701, decimal, date]] = rows(query)
    assert decimal == 1.5
    assert to_string(date) == "2026-03-08"
  end

  test "instants keep theirs, and readings without a zone are in the query's", context do
    tokyo = DateTime.shift_zone!(~U[2026-03-08 06:30:00Z], "Asia/Tokyo", Tzdata.TimeZoneDatabase)
    query = instants(context)
    kolkata = Selecto.timezone(query, "Asia/Kolkata")

    ids = fn query, filter ->
      query |> Selecto.select(["id"]) |> Selecto.filter(filter) |> rows()
    end

    for query <- [query, kolkata], value <- [tokyo, "2026-03-08T15:30:00+09:00"] do
      assert ids.(query, {"paid_at", value}) == [[1]]
      assert ids.(query, {"paid_at", {:in, [value]}}) == [[1]]
      assert ids.(query, {Expr.nullif("paid_at", Expr.lit(value)), nil}) == [[1]]
      assert ids.(query, {Expr.coalesce(["paid_at", Expr.lit(value)]), value}) == [[1]]
    end

    for {query, id} <- [{query, 1}, {kolkata, 2}],
        value <- ["2026-03-08 06:30:00", ~N[2026-03-08 06:30:00]] do
      assert ids.(query, {"paid_at", value}) == [[id]]
      assert ids.(query, {Expr.nullif("paid_at", Expr.lit(value)), nil}) == [[id]]

      assert ids.(
               query,
               {{:computed_value,
                 ["nullif", ["field", "paid_at"], ["literal", to_string(value), "utc_datetime"]]},
                nil}
             ) == [[id]]
    end

    assert query |> ids.({Expr.cast("paid_at", :date), ~D[2026-03-08]}) |> Enum.sort() == [
             [1],
             [2]
           ]

    # This database has no zones to make a local date or an instant with.
    for expression <- [Expr.cast("paid_at", :date), Expr.cast("text", :utc_datetime)] do
      assert {:error, %Selecto.Error{details: %{unsupported_feature: :computed_value}}} =
               kolkata |> Selecto.select([expression]) |> Selecto.execute()
    end
  end

  test "a date or time beside an instant can be part of a group key", context do
    query = instants(context)

    values = [
      "2026-03-08",
      "2026-03-08 06:30:00",
      "2026-03-08T15:30:00+09:00",
      ~D[2026-03-08],
      ~N[2026-03-08 06:30:00],
      ~U[2026-03-08 06:30:00Z]
    ]

    for value <- values,
        literal = Expr.lit(value),
        key <- [
          Expr.coalesce(["paid_at", literal]),
          Expr.nullif("paid_at", literal),
          Expr.case_when([{{"paid_at", :not_null}, {:field, "paid_at"}}], literal),
          {:computed_value,
           ["coalesce", ["field", "paid_at"], ["literal", to_string(value), "utc_datetime"]]}
        ] do
      each = query |> Selecto.select([key]) |> rows() |> List.flatten()

      for selected <- [key, Expr.as(key, "moment")] do
        groups =
          query
          |> Selecto.select([selected, Expr.count()])
          |> Selecto.group_by([key])
          |> rows()

        assert {selected, Map.new(groups, &List.to_tuple/1)} ==
                 {selected, Enum.frequencies(each)}
      end
    end
  end

  defp instants(%{connection: connection}) do
    for sql <- [
          "CREATE TABLE instants (id INTEGER, paid_at TEXT, text TEXT)",
          "INSERT INTO instants VALUES (1, '2026-03-08T06:30:00', '2026-03-08T15:30:00+09:00'), " <>
            "(2, '2026-03-08T01:00:00', '2026-03-08 01:00:00')"
        ],
        do: {:ok, _result} = Adapter.execute(connection, sql, [], [])

    columns = %{id: %{type: :integer}, paid_at: %{type: :utc_datetime}, text: %{type: :string}}

    source = %{
      source_table: "instants",
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }

    Selecto.configure!(%{name: "Instants", source: source, schemas: %{}, joins: %{}}, connection,
      adapter: Adapter
    )
  end
end
