defmodule SelectoDBSQLite.ComputedValues do
  @moduledoc false
  alias Selecto.Dialect.ComputedValue
  alias SelectoDBSQLite.{JsonPath, RuntimeCapabilities}

  @casts %{
    "string" => "TEXT",
    "integer" => "INTEGER",
    "decimal" => "NUMERIC",
    "boolean" => "INTEGER",
    "utc_datetime" => "TEXT"
  }

  def render(
        %{__struct__: Selecto.Dialect.ComputedValue, operation: :month_day, expression: value},
        _query
      ),
      do:
        {:ok,
         [
           "(CAST(strftime('%m', ",
           value,
           ") AS INTEGER) * 100 + CAST(strftime('%d', ",
           value,
           ") AS INTEGER))"
         ]}

  def render(
        %{
          __struct__: Selecto.Dialect.ComputedValue,
          operation: :months_between,
          expression: [start, finish]
        },
        _query
      ),
      do:
        {:ok,
         [
           "((CAST(strftime('%Y', ",
           finish,
           ") AS INTEGER) * 12 + CAST(strftime('%m', ",
           finish,
           ") AS INTEGER)) - (CAST(strftime('%Y', ",
           start,
           ") AS INTEGER) * 12 + CAST(strftime('%m', ",
           start,
           ") AS INTEGER)))"
         ]}

  def render(
        %{__struct__: Selecto.Dialect.ComputedValue, operation: :instant_date, expression: value},
        _query
      ),
      do: {:ok, ["date(", value, ")"]}

  def render(
        %{__struct__: Selecto.Dialect.ComputedValue, operation: :read_clock, expression: value},
        _query
      ),
      do: {:ok, ["datetime(", value, ")"]}

  def render(
        %{
          __struct__: Selecto.Dialect.ComputedValue,
          operation: :period_bound,
          expression: value,
          type: _type
        },
        _query
      ),
      do: {:ok, value}

  def render(
        %{
          __struct__: Selecto.Dialect.ComputedValue,
          operation: operation,
          expression: [start, finish],
          type: "decimal",
          path: []
        },
        _selecto
      )
      when operation in [:hours_between, :fractional_days_between] do
    multiplier = if operation == :hours_between, do: "24.0", else: "1.0"
    {:ok, ["((julianday(", finish, ") - julianday(", start, ")) * ", multiplier, ")"]}
  end

  def render(
        %{
          __struct__: Selecto.Dialect.ComputedValue,
          operation: :epoch_datetime,
          expression: value,
          type: unit,
          path: []
        },
        _selecto
      )
      when unit in ["seconds", "milliseconds"] do
    scale = if unit == "milliseconds", do: "1000.0", else: "1.0"
    {:ok, ["datetime(", value, " / ", scale, ", 'unixepoch')"]}
  end

  def render(
        %ComputedValue{operation: :divide, expression: [left, right], type: "decimal", path: []} =
          fragment,
        _selecto
      )
      when map_size(fragment) == 5 do
    if sql?(left) and present?(left) and sql?(right) and present?(right),
      do: {:ok, ["(CAST(", left, " AS REAL) / CAST(", right, " AS REAL))"]},
      else: invalid(:divide)
  end

  # The date as it is written. `date()` alone would take a number for a Julian day
  # and the text "now" for today; with a time after the first ten characters
  # neither is one, and the result is NULL.
  def render(
        %ComputedValue{operation: :cast, type: "date", path: [], expression: expression} =
          fragment,
        _selecto
      )
      when map_size(fragment) == 5 do
    if sql?(expression) and present?(expression),
      do: {:ok, ["date(substr(", expression, ", 1, 10) || ' 00:00')"]},
      else: invalid(:cast)
  end

  def render(
        %ComputedValue{operation: :cast, type: type, path: [], expression: expression} = fragment,
        _selecto
      )
      when map_size(fragment) == 5 do
    with {:ok, target} <- Map.fetch(@casts, type),
         true <- sql?(expression) and present?(expression) do
      {:ok, ["CAST(", expression, " AS ", target, ")"]}
    else
      _ -> invalid(:cast)
    end
  end

  def render(
        %ComputedValue{
          operation: :json_text,
          type: nil,
          path: [_ | _] = path,
          expression: expression
        } = fragment,
        selecto
      )
      when map_size(fragment) == 5 do
    with true <- sql?(expression) and present?(expression),
         true <- Enum.all?(path, &path_marker?/1),
         :ok <- RuntimeCapabilities.require_feature(selecto, :json_text) do
      # Keep each path marker bound. JSON scalar booleans require
      # their JSON spelling rather than SQLite's extracted integer representation.
      document = "CASE WHEN json_valid(source.doc) THEN source.doc END"
      path_sql = JsonPath.sql(document, path, & &1)

      {:ok,
       [
         "(SELECT CASE WHEN json_valid(selecto_computed.doc) THEN CASE json_type(selecto_computed.doc, selecto_computed.path) ",
         "WHEN 'true' THEN 'true' WHEN 'false' THEN 'false' WHEN 'null' THEN NULL ",
         "ELSE CAST(json_extract(selecto_computed.doc, selecto_computed.path) AS TEXT) END END ",
         "FROM (SELECT source.doc, ",
         path_sql,
         " AS path FROM (SELECT ",
         expression,
         " AS doc) AS source) AS selecto_computed)"
       ]}
    else
      {:error, _} = error -> error
      _ -> invalid(:json_text)
    end
  end

  # Whole calendar days from start to end. SQLite keeps dates and datetimes
  # as text; date() reads either and drops the time of day.
  def render(
        %ComputedValue{
          operation: :days_between,
          expression: [start, finish],
          type: "integer",
          path: []
        } = fragment,
        _selecto
      )
      when map_size(fragment) == 5 do
    if sql?(start) and present?(start) and sql?(finish) and present?(finish),
      do:
        {:ok,
         [
           "CAST(julianday(date(",
           finish,
           ")) - julianday(date(",
           start,
           ")) AS INTEGER)"
         ]},
      else: invalid(:days_between)
  end

  def render(_fragment, _selecto), do: invalid(:unknown)

  defp path_marker?({:param, value}) when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z0-9_]+\z/, value)

  defp path_marker?(_), do: false

  defp sql?(value) when is_binary(value), do: true
  defp sql?(value) when is_integer(value), do: value in 0..255
  defp sql?({:param, _}), do: true
  defp sql?(value) when is_list(value), do: Enum.all?(value, &sql?/1)
  defp sql?(_), do: false
  defp present?(value) when is_binary(value), do: byte_size(value) > 0
  defp present?(value) when is_list(value), do: Enum.any?(value, &present?/1)
  defp present?(_), do: true

  defp invalid(operation),
    do:
      {:error,
       Selecto.Error.validation_error("Invalid SQLite computed-value fragment", %{
         operation: operation,
         unsupported_feature: :computed_value
       })}
end
