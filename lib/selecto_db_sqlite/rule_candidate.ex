defmodule SelectoDBSQLite.RuleCandidate do
  @moduledoc false
  alias Selecto.Write.{Error, RecordState, RuleCandidateRequest}
  alias SelectoDBSQLite.{Adapter, InsertAdmission, TypedValue}

  # The types whose values SQLite holds as text.
  @text_kinds ~w(string text uuid date time naive_datetime utc_datetime)

  @declaration ~r/\A[A-Z][A-Z0-9_]*(?:\(\s*\d+\s*(?:,\s*\d+\s*)?\))?\z/

  def project(connection, %RuleCandidateRequest{} = request, opts) do
    with true <- request.operation in [:insert, :update, :delete],
         true <-
           request.format == "selecto.rule_candidate_request" and request.format_version == 1,
         true <- is_map(request.values) and is_map(request.field_types),
         {:ok, table} <- table(request.relation),
         {:ok, schema} <- InsertAdmission.storage_schema(connection, table, opts),
         {:ok, request} <- available_dependencies(request, schema),
         {unread, request} = unread(request, &projectable?(request, schema, &1)),
         {:ok, request} <- SelectoDBSQLite.Mutation.resolve(connection, request, opts),
         {:ok, fields, definitions, params} <- columns(request, schema) do
      connection
      |> project_row(request, fields, definitions, params, opts)
      |> with_unread(unread)
    else
      {:error, %Error{details: %{fields: _}}} = error -> error
      _ -> pending()
    end
  rescue
    _ -> pending()
  end

  defp table(relation) do
    case String.split(to_string(relation), ".") do
      [name] when name != "" -> {:ok, name}
      ["main", name] when name != "" -> {:ok, name}
      _ -> :error
    end
  end

  # A column that no rule reads is left as it is when the private row cannot hold
  # it, such as one with a JSON value or an array.
  defp unread(request, projectable?) do
    case Map.get(request.context, :selecto_rule_candidate_dependencies, :all) do
      :all ->
        {%{}, request}

      dependencies ->
        read = MapSet.new(dependencies, &to_string/1)

        {unread, values} =
          Map.split_with(request.values, fn {field, _value} ->
            not MapSet.member?(read, to_string(field)) and not projectable?.(to_string(field))
          end)

        {unread, %{request | values: values}}
    end
  end

  defp with_unread({:ok, %RecordState{} = state}, unread) do
    values = Map.new(unread, fn {field, value} -> {to_string(field), value} end)
    {:ok, %{state | values: Map.merge(values, state.values)}}
  end

  defp with_unread(error, _unread), do: error

  # A generated or unknown column is not one to leave out: it is refused below.
  defp projectable?(request, schema, field) do
    type = Enum.find_value(request.field_types, fn {k, v} -> to_string(k) == field && v end)

    case Map.get(schema, field) do
      %{hidden: 0, declared_type: declared} ->
        scalar_type?(type) and Regex.match?(@declaration, declared) and
          compatible?(TypedValue.kind(type), declared)

      _ ->
        true
    end
  end

  # An array type is a tuple, or is not among the declared types at all.
  defp scalar_type?(type), do: not is_nil(type) and (is_atom(type) or is_binary(type))

  defp columns(request, schema) do
    types = Map.new(request.field_types, fn {field, type} -> {to_string(field), type} end)

    values = Map.new(request.values, fn {field, value} -> {to_string(field), value} end)

    if Enum.all?(values, fn {field, _} -> Map.has_key?(types, field) end) do
      values
      |> Enum.sort()
      |> Enum.reduce_while({:ok, [], [], []}, fn {field, value},
                                                 {:ok, fields, definitions, params} ->
        kind = types |> Map.fetch!(field) |> TypedValue.kind()

        with %{hidden: 0} = column <- Map.get(schema, field),
             true <- Regex.match?(@declaration, column.declared_type) do
          if request.operation == :insert and is_nil(value) and column.rowid_alias do
            # Availability already refused this value if any rule consumes it.
            {:cont, {:ok, fields, definitions, params}}
          else
            with true <- compatible?(kind, column.declared_type),
                 {:ok, value} <- parameter(kind, value) do
              definition =
                Adapter.quote_identifier(field) <>
                  " " <>
                  column.declared_type <>
                  " COLLATE " <> Adapter.quote_identifier(column.collation)

              {:cont,
               {:ok, fields ++ [{field, kind}], definitions ++ [definition], params ++ [value]}}
            else
              _ -> {:halt, pending(field)}
            end
          end
        else
          _ -> {:halt, pending(field)}
        end
      end)
    else
      pending()
    end
  end

  defp available_dependencies(request, schema) do
    types = Map.new(request.field_types, fn {field, type} -> {to_string(field), type} end)
    values = Map.new(request.values, fn {field, value} -> {to_string(field), value} end)
    dependencies = Map.get(request.context, :selecto_rule_candidate_dependencies, :all)
    dependencies = if dependencies == :all, do: Map.keys(types), else: dependencies

    if is_list(dependencies) do
      dependencies
      |> Enum.reduce_while({:ok, values}, fn field, {:ok, current} ->
        field = to_string(field)

        case Map.get(schema, field) do
          %{rowid_alias: true} when request.operation == :insert ->
            if Map.get(current, field) == nil,
              do: {:halt, pending(field)},
              else: {:cont, {:ok, current}}

          %{default_sql: default} ->
            cond do
              not Map.has_key?(types, field) ->
                {:halt, pending(field)}

              Map.has_key?(current, field) ->
                {:cont, {:ok, current}}

              request.operation == :insert and is_nil(default) ->
                {:cont, {:ok, Map.put(current, field, nil)}}

              true ->
                {:halt, pending(field)}
            end

          _ ->
            {:halt, pending(field)}
        end
      end)
      |> case do
        {:ok, values} ->
          {:ok, %{request | values: values}}

        error ->
          error
      end
    else
      pending()
    end
  end

  defp compatible?(kind, declared) when kind in ["integer", "bigint"],
    do: String.contains?(declared, "INT")

  defp compatible?("boolean", declared),
    do: String.contains?(declared, "INT") or declared == "BOOLEAN"

  defp compatible?(kind, declared) when kind in ["decimal", "numeric"],
    do: Regex.match?(~r/\A(?:NUMERIC|DECIMAL)(?:\(\s*\d+\s*(?:,\s*\d+\s*)?\))?\z/, declared)

  # No UUID reads as a number, so a column of the type UUID keeps its text.
  defp compatible?("uuid", "UUID"), do: true

  defp compatible?(kind, declared)
       when kind in @text_kinds,
       do: not String.contains?(declared, "INT") and Regex.match?(~r/CHAR|CLOB|TEXT/, declared)

  defp compatible?(_, _), do: false

  defp parameter(_, nil), do: {:ok, nil}
  defp parameter(_, %Decimal{} = value), do: {:ok, Decimal.to_string(value, :normal)}
  defp parameter(_, %Date{} = value), do: {:ok, Date.to_iso8601(value)}
  defp parameter(_, %Time{} = value), do: {:ok, Time.to_iso8601(value)}
  defp parameter(_, %NaiveDateTime{} = value), do: {:ok, NaiveDateTime.to_iso8601(value)}
  defp parameter(_, %DateTime{} = value), do: {:ok, DateTime.to_iso8601(value)}

  defp parameter(_, value)
       when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value),
       do: {:ok, value}

  defp parameter(_, _), do: :error

  defp project_row(_connection, request, [], _definitions, _params, _opts),
    do: {:ok, %RecordState{values: request.values, complete?: true, protection: :serializable}}

  defp project_row(connection, request, fields, definitions, params, opts) do
    name =
      Adapter.quote_identifier(
        "selecto_rule_candidate_" <> Integer.to_string(System.unique_integer([:positive]))
      )

    savepoint =
      "selecto_rule_projection_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    with {:ok, _} <- Adapter.execute(connection, "SAVEPOINT " <> savepoint, [], opts) do
      result =
        try do
          with {:ok, _} <-
                 Adapter.execute(
                   connection,
                   "CREATE TEMP TABLE " <> name <> "(" <> Enum.join(definitions, ",") <> ")",
                   [],
                   opts
                 ),
               {:ok, _} <-
                 Adapter.execute(
                   connection,
                   "INSERT INTO " <>
                     name <> " VALUES(" <> Enum.map_join(fields, ",", fn _ -> "?" end) <> ")",
                   params,
                   opts
                 ),
               {:ok, %{rows: [row]}} <-
                 Adapter.execute(connection, "SELECT * FROM " <> name, [], opts),
               {:ok, projected} <- canonical(fields, row) do
            values =
              request.values
              |> Map.new(fn {field, value} -> {to_string(field), value} end)
              |> Map.merge(projected)

            {:ok, %RecordState{values: values, complete?: true, protection: :serializable}}
          else
            _ -> pending()
          end
        rescue
          _ -> pending()
        catch
          _, _ -> pending()
        end

      with {:ok, _} <-
             Adapter.execute(connection, "ROLLBACK TO SAVEPOINT " <> savepoint, [], opts),
           {:ok, _} <- Adapter.execute(connection, "RELEASE SAVEPOINT " <> savepoint, [], opts) do
        result
      else
        _ -> pending()
      end
    else
      _ -> pending()
    end
  end

  defp canonical(fields, row) do
    Enum.zip(fields, row)
    |> Enum.reduce_while({:ok, %{}}, fn {{field, kind}, value}, {:ok, values} ->
      case scalar(kind, value) do
        {:ok, value} -> {:cont, {:ok, Map.put(values, field, value)}}
        _ -> {:halt, pending()}
      end
    end)
  end

  defp scalar(_, nil), do: {:ok, nil}

  defp scalar(kind, value) when kind in ["integer", "bigint"] and is_integer(value),
    do: {:ok, value}

  defp scalar("boolean", value) when value in [0, 1], do: {:ok, value == 1}

  defp scalar(kind, value) when kind in ["decimal", "numeric"] and is_integer(value),
    do: {:ok, Decimal.new(value)}

  defp scalar(kind, value) when kind in ["decimal", "numeric"] and is_float(value),
    do: {:ok, Decimal.from_float(value)}

  defp scalar(kind, value)
       when kind in @text_kinds and is_binary(value),
       do: {:ok, value}

  defp scalar(_, _), do: :error

  # The field is named: a rule reads it, or it cannot be left out.
  defp pending(field) do
    {:error, %Error{} = error} = pending()
    {:error, %{error | details: Map.put(error.details, :fields, [field])}}
  end

  defp pending do
    {:error,
     Error.new(:validation, "SQLite cannot establish the stored rule candidate",
       details: %{code: :required_data_rule_pending, adapter: :sqlite}
     )}
  end
end
