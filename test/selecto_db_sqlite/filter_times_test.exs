defmodule SelectoDBSQLite.FilterTimesTest do
  @moduledoc """
  Updates, deletes and the host's filters choose the rows that a read of the same
  filter shows, whatever zone the session, the host or the caller has.
  """
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.Adapter, as: Adapter

  @rows [
    {1, "2026-01-12T00:00:00"},
    {2, "2026-01-12T07:00:00"},
    {3, "2026-01-11T15:00:00"},
    # Two in each pass of the hour that Denver repeats, and one between two seconds.
    {4, "2026-11-01T07:15:00"},
    {5, "2026-11-01T07:45:00"},
    {6, "2026-11-01T08:15:00"},
    {7, "2026-11-01T08:45:00"},
    {8, "2026-11-01T08:45:00.250"}
  ]
  @fields ~w(paid_at created_at seconds millis)
  @tokyo DateTime.from_naive!(~N[2026-01-12 00:00:00], "Asia/Tokyo", Tzdata.TimeZoneDatabase)

  for zone <- [nil, "UTC", "America/Denver", "Asia/Tokyo"] do
    describe "query in #{zone || "no zone"}" do
      @describetag zone: zone

      setup %{zone: zone} do
        connection = open()
        host = configure(connection, %{})
        query = if zone, do: Selecto.timezone(host, zone), else: host
        %{connection: connection, host: host, query: query, effective: zone || "UTC"}
      end

      test "updates and deletes change the rows that the filter reads", ctx do
        for field <- @fields,
            {name, value} <- values(),
            # The column holds whole seconds: a part of one is refused.
            field != "seconds" or name not in [:fraction, :naive],
            filter <- filters(field, value) do
          query = Selecto.filter(ctx.query, filter)
          shown = read(query)

          for operation <- [:update, :delete] do
            assert {name, filter, operation, write(ctx, operation, query)} ==
                     {name, filter, operation, shown}
          end
        end
      end

      test "a time with a part of a second is refused on a column of seconds", ctx do
        for name <- [:fraction, :naive], filter <- filters("seconds", values()[name]) do
          assert {name, filter, {:error, %Selecto.Error{}}} =
                   {name, filter,
                    ctx.query
                    |> Selecto.filter(filter)
                    |> Selecto.select(["id"])
                    |> Selecto.execute()}
        end
      end

      test "a value without an offset is read in the effective zone", ctx do
        for {field, zone} <- [
              {"paid_at", ctx.effective},
              {"seconds", ctx.effective},
              {"millis", ctx.effective},
              # Without a zone of its own, the column is compared with stored UTC.
              {"created_at", "Etc/UTC"}
            ],
            value <- [
              "2026-01-12",
              "2026-01-12 00:00:00",
              ~D[2026-01-12],
              ~N[2026-01-12 00:00:00]
            ] do
          id = %{"UTC" => 1, "Etc/UTC" => 1, "America/Denver" => 2, "Asia/Tokyo" => 3}[zone]
          query = Selecto.filter(ctx.query, {field, value})
          assert {field, value, read(query)} == {field, value, [id]}
          assert {field, value, write(ctx, :update, query)} == {field, value, [id]}
        end
      end

      test "the caller's zone does not move the host's filters", ctx do
        for field <- @fields, value <- ["2026-01-12", ~N[2026-01-12 00:00:00]] do
          filter = {field, value}
          shown = ctx.host |> Selecto.filter(filter) |> read()
          required = configure(ctx.connection, %{required_filters: [filter]})
          required = if ctx.zone, do: Selecto.timezone(required, ctx.zone), else: required

          for query <- [
                required,
                Selecto.Tenant.host_filter(ctx.query, [filter]),
                Selecto.Tenant.require_tenant_filter(ctx.query, filter)
              ] do
            assert {filter, read(query)} == {filter, shown}
            assert {filter, write(ctx, :update, query)} == {filter, shown}
          end
        end
      end
    end
  end

  test "a nested sync deletes the children that their filters read" do
    connection = open()
    sql(connection, "CREATE TABLE accounts AS SELECT *, 'old' AS name FROM filter_times")
    later = DateTime.to_unix(~U[2027-01-01 00:00:00Z])

    sql(
      connection,
      "UPDATE accounts SET paid_at = '2027-01-01T00:00:00', created_at = '2027-01-01T00:00:00', " <>
        "seconds = #{later}, millis = #{later * 1000}"
    )

    sql(connection, "CREATE UNIQUE INDEX account_ids ON accounts (id)")

    sql(
      connection,
      "ALTER TABLE filter_times ADD COLUMN account_id INTEGER DEFAULT 1"
    )

    for field <- @fields, zone <- ["UTC", "America/Denver", "Asia/Tokyo"] do
      filter = {field, {:gte, "2026-01-12"}}
      children = configure(connection, %{required_filters: [filter]})
      all = configure(connection, %{})
      options = [default_timezone: zone]
      sql(connection, "DELETE FROM filter_times")
      fill(connection)

      shown =
        children |> Selecto.select(["id"]) |> Selecto.order_by(["id"]) |> Selecto.execute(options)

      assert {:ok, {shown, _columns, _aliases}} = shown

      # As the filter of the children's domain, and as one that the host sets.
      for engine <- [
            accounts(connection, children.domain),
            connection
            |> accounts(all.domain)
            |> Selecto.Tenant.require_tenant_filter(filter)
          ] do
        sql(connection, "DELETE FROM filter_times")
        fill(connection)

        assert {:ok, _result} =
                 engine
                 |> Selecto.write()
                 |> SelectoUpdato.update(%{name: "new", times: []})
                 |> SelectoUpdato.filter({"id", 1})
                 |> SelectoUpdato.execute(options)

        left = List.flatten(sql(connection, "SELECT id FROM filter_times"))
        deleted = for {id, _text} <- @rows, id not in left, do: id
        assert {field, zone, deleted} == {field, zone, List.flatten(shown)}
      end
    end
  end

  defp accounts(connection, children) do
    children =
      children
      |> put_in([:source, :columns, :account_id], %{type: :integer})
      |> update_in([:source, :fields], &[:account_id | &1])

    columns =
      children.source.columns |> Map.delete(:account_id) |> Map.put(:name, %{type: :string})

    Selecto.configure!(
      %{
        name: "Accounts",
        source: %{
          source_table: "accounts",
          primary_key: :id,
          fields: Map.keys(columns),
          redact_fields: [],
          columns: columns,
          associations: %{}
        },
        schemas: %{},
        joins: %{},
        writes: %{
          operations: %{update: %{enabled: true}},
          fields: %{name: %{updatable: true}},
          relationships: %{
            times: %{
              writable: true,
              cardinality: :many,
              ownership: :owned,
              allowed_ops: [:delete],
              domain: children,
              child_key: :account_id,
              parent_key: :id,
              strategy: :sync,
              identity_fields: [:id],
              delete_missing: true
            }
          }
        }
      },
      connection,
      adapter: Adapter
    )
  end

  defp values do
    [
      date: "2026-01-12",
      reading: "2026-01-12 00:00:00",
      repeated: "2026-11-01 01:30:00",
      fraction: "2026-11-01T08:45:00.100Z",
      offset: "2026-01-12T00:00:00+09:00",
      datetime: @tokyo,
      naive: ~N[2026-11-01 08:45:00.250000],
      day: ~D[2026-11-01]
    ]
  end

  defp filters(field, value) do
    Enum.map([:=, :!=, :<, :<=, :>, :>=], &{field, {&1, value}}) ++
      [
        {field, {:in, [value, "2026-01-12T07:00:00Z"]}},
        {field, {:between, "2026-01-11", value}},
        {:not, {field, {:<, value}}},
        {:or, [{field, value}, {:and, [{field, {:>, value}}, {"id", {:<, 8}}]}]}
      ]
  end

  defp read(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(["id"]) |> Selecto.order_by(["id"]) |> Selecto.execute()

    List.flatten(rows)
  end

  # The rows that the write changed.
  defp write(ctx, operation, query) do
    write = SelectoUpdato.new(query.domain, adapter: Adapter, connection: ctx.connection)

    write =
      if operation == :update,
        do: SelectoUpdato.update(write, %{touched: 1}),
        else: SelectoUpdato.delete(write)

    write
    |> SelectoUpdato.enforce_query(query)
    |> SelectoUpdato.expected_cardinality(:many)
    |> SelectoUpdato.execute(query)

    if operation == :update do
      changed = sql(ctx.connection, "SELECT id FROM filter_times WHERE touched = 1 ORDER BY id")
      sql(ctx.connection, "UPDATE filter_times SET touched = 0")
      List.flatten(changed)
    else
      left = sql(ctx.connection, "SELECT id FROM filter_times")
      sql(ctx.connection, "DELETE FROM filter_times")
      fill(ctx.connection)
      Enum.map(@rows, &elem(&1, 0)) -- List.flatten(left)
    end
  end

  defp fill(connection) do
    rows =
      Enum.map_join(@rows, ", ", fn {id, text} ->
        {:ok, instant, 0} = DateTime.from_iso8601(text <> "Z")

        "(#{id}, '#{text}', '#{text}', #{DateTime.to_unix(instant)}, " <>
          "#{DateTime.to_unix(instant, :millisecond)}, 0)"
      end)

    sql(
      connection,
      "INSERT INTO filter_times (id, paid_at, created_at, seconds, millis, touched) VALUES " <>
        rows
    )
  end

  defp open do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    sql(
      connection,
      "CREATE TABLE filter_times (id INTEGER PRIMARY KEY, paid_at TEXT, " <>
        "created_at TEXT, seconds INTEGER, millis INTEGER, touched INTEGER)"
    )

    fill(connection)
    connection
  end

  defp sql(connection, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(connection, statement, [], [])
    rows
  end

  defp configure(connection, extra) do
    epoch = &%{type: :integer, presentation_type: :utc_datetime, datetime_storage: &1}

    columns = %{
      id: %{type: :integer},
      paid_at: %{type: :utc_datetime},
      created_at: %{type: :utc_datetime, storage: :naive_utc},
      seconds: epoch.(:unix_seconds),
      millis: epoch.(:unix_milliseconds),
      touched: %{type: :integer, write: %{updatable: true}}
    }

    %{
      name: "Filter times",
      source: %{
        source_table: "filter_times",
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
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
end
