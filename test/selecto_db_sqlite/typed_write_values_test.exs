defmodule SelectoDBSQLite.TypedWriteValuesTest do
  @moduledoc """
  SQLite stores any text in a typed column, so a write takes only the values of
  the declared type, the same ones in every kind of write.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @writes [:insert, :guarded_insert, :update, :upsert_new, :upsert_old] ++
            [:child_insert, :child_update]

  # Each with the text that the column then holds.
  @valid [
    {:starts, "09:30:00", "09:30:00"},
    {:starts, "09:30:00.250", "09:30:00.250"},
    {:starts, ~T[09:30:00], "09:30:00"},
    {:day, "2026-02-28", "2026-02-28"},
    {:day, ~D[2026-02-28], "2026-02-28"},
    {:at, "2026-02-28T09:30:00Z", "2026-02-28T09:30:00"},
    {:at, "2026-02-28T18:30:00+09:00", "2026-02-28T09:30:00"},
    {:at, ~U[2026-02-28 09:30:00Z], "2026-02-28T09:30:00"},
    {:local, "2026-02-28T09:30:00", "2026-02-28T09:30:00"},
    {:local, ~N[2026-02-28 09:30:00], "2026-02-28T09:30:00"},
    {:amount, "12.3400", 12.34},
    {:amount, Decimal.new("12.5"), 12.5},
    {:amount, 12, 12},
    {:amount, "1e3", 1000},
    {:amount, "01", 1},
    {:ref, "2b2b2b2b-2b2b-4b2b-8b2b-2b2b2b2b2b2b", "2b2b2b2b-2b2b-4b2b-8b2b-2b2b2b2b2b2b"},
    {:uid, "2b2b2b2b-2b2b-4b2b-8b2b-2b2b2b2b2b2b", "2b2b2b2b-2b2b-4b2b-8b2b-2b2b2b2b2b2b"}
  ]

  @invalid [
    starts: "25:99",
    starts: "soon",
    starts: "",
    day: "2026-02-30",
    day: "soon",
    at: "soon",
    local: "2026-02-30T00:00:00",
    amount: "abc",
    amount: "12abc",
    amount: "",
    amount: "NaN",
    amount: "Infinity",
    amount: "0x10",
    amount: "1e400",
    ref: "2b2b2b2b"
  ]

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    for {table, parent} <- [visits: "", slots: "parent_id INTEGER REFERENCES visits (id), "] do
      sql(
        db,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, #{parent}tenant_id TEXT, " <>
          "note TEXT, starts TEXT, day TEXT, at TEXT, local TEXT, amount NUMERIC, ref TEXT, uid UUID, code TEXT, UNIQUE (tenant_id, code))"
      )
    end

    %{db: db}
  end

  test "a value of the type is stored", %{db: db} do
    for write <- @writes, {field, value, stored} <- @valid do
      assert {write, field, value, {:ok, _result}} =
               {write, field, value, write(db, write, field, value)}

      assert {write, field, value, stored(db, write, field)} == {write, field, value, [[stored]]}
    end
  end

  test "a limited insert compares each value that an update takes", %{db: db} do
    for {field, value, stored} <- @valid do
      limited = &Map.put(&1, :required_filters, [{to_string(field), stored}])

      assert {field, value, {:ok, _result}} =
               {field, value, write(db, :insert, field, value, limited)}

      assert {field, value, stored(db, :insert, field)} == {field, value, [[stored]]}
    end
  end

  test "a value that is none is refused before it is stored", %{db: db} do
    for write <- @writes, {field, value} <- @invalid do
      assert {write, field, value, {:error, error}} =
               {write, field, value, write(db, write, field, value)}

      assert {write, field, value, code(error)} == {write, field, value, :invalid_value}

      assert {write, field, value, stored(db, write, field)} ==
               {write, field, value, untouched(write)}
    end
  end

  test "a missing value is stored as none", %{db: db} do
    for write <- @writes, field <- [:starts, :day, :at, :local, :amount] do
      assert {write, field, {:ok, _result}} = {write, field, write(db, write, field, nil)}
      assert {write, field, stored(db, write, field)} == {write, field, [[nil]]}
    end
  end

  test "a rule of the data sees each type as it is stored", %{db: db} do
    for {field, op, allowed, refused} <- [
          {:starts, "presence.required", ~T[09:30:00], nil},
          {:starts, "presence.required", "09:30:00", nil},
          {:at, "presence.required", ~U[2026-02-28 09:30:00Z], nil},
          {:day, "presence.required", "2026-02-28", nil},
          {:amount, "number.gt", "12.5", "-1"}
        ],
        write <- [:child_insert, :child_update] do
      ruled = &rule(&1, field, op)

      assert {write, field, {:ok, _result}} =
               {write, field, write(db, write, field, allowed, ruled)}

      if refused do
        assert {:error, %{code: :data_rule_failed}} = write(db, write, field, refused, ruled)
      end
    end
  end

  defp code(%{code: code}), do: code
  defp code(%{type: type}), do: type

  defp untouched(write) when write in [:update, :upsert_old, :child_update], do: [[nil]]
  defp untouched(_write), do: []

  defp stored(db, write, field) do
    table = if write in [:child_insert, :child_update], do: "slots", else: "visits"
    sql(db, "SELECT #{field} FROM #{table} WHERE id = 7")
  end

  defp write(db, write, field, value, change \\ & &1) do
    sql(db, "DELETE FROM slots")
    sql(db, "DELETE FROM visits")
    sql(db, "INSERT INTO visits (id, tenant_id) VALUES (1, 'acme')")

    if write in [:update, :upsert_old],
      do: sql(db, "INSERT INTO visits (id, tenant_id, code) VALUES (7, 'acme', 'c')")

    if write == :child_update,
      do: sql(db, "INSERT INTO slots (id, parent_id, tenant_id) VALUES (7, 1, 'acme')")

    engine =
      change
      |> domain()
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.with_tenant("acme")

    row = %{"id" => 7, "tenant_id" => "acme", "code" => "c", to_string(field) => value}

    engine
    |> Selecto.write()
    |> operation(write, row, engine)
    |> SelectoUpdato.execute(engine)
  end

  defp operation(write, :insert, row, _engine), do: SelectoUpdato.insert(write, row)

  defp operation(write, :guarded_insert, row, engine) do
    write
    |> SelectoUpdato.insert(row)
    |> SelectoUpdato.enforce_query(Selecto.filter(engine, {"id", 7}))
  end

  defp operation(write, :update, row, _engine) do
    write
    |> SelectoUpdato.update(Map.drop(row, ["id", "tenant_id", "code"]))
    |> SelectoUpdato.filter({"id", 7})
  end

  defp operation(write, kind, row, _engine) when kind in [:upsert_new, :upsert_old],
    do: write |> SelectoUpdato.upsert(row) |> SelectoUpdato.conflict_target(["tenant_id", "code"])

  defp operation(write, kind, row, _engine) do
    slots =
      if kind == :child_insert,
        do: %{"mode" => "delta", "create" => [row]},
        else: %{"mode" => "delta", "update" => [Map.drop(row, ["tenant_id", "code"])]}

    write
    |> SelectoUpdato.update(%{"slots" => slots, "note" => "seen"})
    |> SelectoUpdato.filter({"id", 1})
  end

  defp rule(domain, field, op) do
    bound = if op == "number.gt", do: %{bound: "0"}, else: %{}

    Map.put(domain, :rules, %{
      schema: "selecto.data_rules.v1",
      definitions: %{valid: %{version: 1, test: Map.put(bound, :op, op)}},
      normalizers: %{},
      bindings: %{
        valid: %{
          subject: %{scope: :candidate, path: [field]},
          operations: [:insert, :update],
          rule: %{id: :valid, version: 1}
        }
      }
    })
  end

  defp domain(change) do
    slots = %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete],
      domain: "slots" |> domain(%{parent_id: %{type: :integer}}, %{}) |> change.(),
      child_key: :parent_id,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: true,
      write: %{modes: [:delta], create: true, update: true, delete: true}
    }

    domain("visits", %{}, %{slots: slots})
  end

  defp domain(table, more, relationships) do
    columns =
      Map.merge(more, %{
        id: %{type: :integer},
        tenant_id: %{type: :string},
        note: %{type: :string},
        code: %{type: :string},
        starts: %{type: :time},
        day: %{type: :date},
        at: %{type: :utc_datetime},
        local: %{type: :naive_datetime},
        amount: %{type: :decimal},
        ref: %{type: :uuid},
        uid: %{type: :uuid}
      })

    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [["tenant_id", "code"]]}
        },
        fields:
          Map.new(columns, fn {name, _column} ->
            {name,
             %{insertable: true, updatable: name not in [:id, :tenant_id, :parent_id, :code]}}
          end),
        relationships: relationships
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
