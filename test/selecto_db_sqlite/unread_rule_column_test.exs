defmodule SelectoDBSQLite.UnreadRuleColumnTest do
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter
  alias SelectoUpdato.{DirectWrite, Mutation}

  @types %{
    "id" => "integer",
    "a" => "integer",
    "ratio" => "float",
    "body" => "json",
    "tags" => {:array, :string}
  }

  @both ["insert", "update"]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(connection) end)

    sql(
      connection,
      "CREATE TABLE wide(id INTEGER PRIMARY KEY, a INTEGER, ratio REAL, body JSON, tags TEXT)"
    )

    sql(connection, ~s|INSERT INTO wide VALUES(1, 1, 1.5, '{"n":1}', '["x"]')|)

    %{
      connection: connection,
      runtime: %Selecto{adapter: Adapter, connection: connection}
    }
  end

  @rules %{
    "schema" => "selecto.data_rules.v1",
    "definitions" => %{
      "positive" => %{"version" => 1, "test" => %{"op" => "number.gt", "bound" => "0"}}
    },
    "normalizers" => %{},
    "bindings" => %{
      "positive" => %{
        "subject" => %{"scope" => "candidate", "path" => ["a"]},
        "rule" => %{"id" => "positive", "version" => 1}
      }
    }
  }

  defp domain(:elixir) do
    writable = %{"insertable" => true, "updatable" => true}

    {:ok, domain} =
      DirectWrite.import_domain(%{
        "name" => "wide",
        "source" => %{
          "source_table" => "wide",
          "primary_key" => "id",
          "fields" => Map.keys(@types),
          "columns" => Map.new(@types, fn {field, type} -> {field, %{"type" => type}} end),
          "associations" => %{}
        },
        "schemas" => %{},
        "joins" => %{},
        "rules" => @rules,
        "writes" => %{
          "operations" => %{"insert" => %{"enabled" => true}, "update" => %{"enabled" => true}},
          "fields" => Map.new(@types, fn {field, _type} -> {field, writable} end)
        }
      })

    domain
  end

  defp domain(:format_3) do
    columns =
      Map.new(@types, fn
        {"id", type} -> {"id", %{"type" => type, "write" => ["insert"]}}
        {"tags", _type} -> {"tags", %{"type" => "array", "items" => "string", "write" => @both}}
        {field, type} -> {field, %{"type" => type, "write" => @both}}
      end)

    {:ok, domain} =
      %{
        "schema_version" => 3,
        "name" => "wide",
        "source" => %{
          "source_table" => "wide",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => columns,
          "rules" => @rules
        },
        "writes" => %{"insert" => %{}, "update" => %{}}
      }
      |> Jason.encode!()
      |> Selecto.Domain.load_json()

    domain
  end

  for form <- [:elixir, :format_3] do
    @form form
    test "a data rule leaves float, JSON and array columns that it does not read alone, #{form}",
         context do
      unread(context, domain(@form))
    end
  end

  defp unread(%{connection: connection, runtime: runtime}, domain) do
    stored = "SELECT a, ratio, json(body), json(tags) FROM wide WHERE id = 1"

    update = fn values ->
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.filter({"id", 1})
      |> SelectoUpdato.update(values)
      |> SelectoUpdato.execute(runtime)
    end

    assert {:ok, _} = update.(%{"a" => 2})
    assert [[2, 1.5, ~s|{"n":1}|, ~s|["x"]|]] = sql(connection, stored)

    assert {:ok, _} = update.(%{"a" => Mutation.increment("a", 3), "body" => %{"n" => 2}})
    assert [[5, 1.5, ~s|{"n":2}|, ~s|["x"]|]] = sql(connection, stored)

    assert {:error, %{details: %{code: :data_rule_failed}}} =
             update.(%{"a" => -1, "tags" => ["y"]})

    assert [[5, 1.5, ~s|{"n":2}|, ~s|["x"]|]] = sql(connection, stored)

    assert {:ok, _} =
             domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.insert(%{"id" => 2, "a" => 1, "ratio" => 0.5, "tags" => ["z"]})
             |> SelectoUpdato.execute(runtime)

    assert [[0.5, ~s|["z"]|]] = sql(connection, "SELECT ratio, json(tags) FROM wide WHERE id = 2")
  end

  defp sql(connection, text) do
    {:ok, result} = Adapter.execute(connection, text, [], [])
    result.rows
  end
end
