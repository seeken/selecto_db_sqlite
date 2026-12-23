defmodule SelectoDBSQLite.TimeText do
  @moduledoc false

  # SQLite keeps timestamps as text, and the same time has many texts: with a
  # space or a `T`, with any number of decimals, with `Z` or an offset. They
  # compare here by a key of one length, `2026-01-12 03:00:00.000000000`, which
  # sorts as the times do. SQLite's own functions keep three decimals and round, so
  # they read the whole seconds only. Text that they cannot read has no key: NULL.

  alias Selecto.Builder.TimeText, as: Kinds
  alias Selecto.Dialect.TimeText

  @date "'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*'"
  @seconds "'%Y-%m-%d %H:%M:%S'"
  @digits "'0123456789'"
  @key_length 29

  @operators ["=", "!=", "<", "<=", ">", ">="]
  @lists ["IN", "NOT IN"]
  @from ["=", ">", ">=", "IN"]
  @to ["=", "<", "<=", "IN"]

  @spec render(TimeText.t(), term()) :: {:ok, iodata()} | {:error, term()}
  def render(%TimeText{operation: :key} = fragment, _selecto),
    do: {:ok, key(fragment.kind, fragment.expression)}

  def render(%TimeText{operation: :compare, operator: operator} = fragment, _selecto)
      when operator in @operators or operator in @lists,
      do: {:ok, compare(fragment)}

  def render(%TimeText{operation: :tag, kind: kind, expression: sql}, _selecto),
    do: {:ok, ["(", key(kind, sql), " || ", sql, ")"]}

  def render(%TimeText{operation: :untag, expression: sql}, _selecto),
    do: {:ok, ["substr(", sql, ", ", to_string(@key_length + 1), ")"]}

  # The key without the zeros that end it, as ISO text.
  def render(%TimeText{operation: :canonical, kind: kind, expression: sql}, _selecto) do
    zone = if kind == :instant, do: " || 'Z'", else: ""
    text = ["replace(rtrim(rtrim(", key(kind, sql), ", '0'), '.'), ' ', 'T')", zone]
    {:ok, ["ifnull(", text, ", ", sql, ")"]}
  end

  def render(%TimeText{operation: :guard, kind: kind, values: [left, right]}, _selecto),
    do: {:ok, [same_days(kind, left, right), " AND ", same_days(kind, right, left)]}

  def render(%TimeText{} = fragment, _selecto),
    do: {:error, {:unsupported_time_text, fragment.operation, fragment.operator}}

  @doc "The key of stored text."
  @spec key(TimeText.kind(), iodata()) :: iodata()
  def key(kind, sql) do
    [
      ["(CASE WHEN ", sql, " GLOB ", @date, " THEN strftime(", @seconds, ", "],
      whole_seconds(kind, sql),
      [") || CASE WHEN substr(", sql, ", 20, 1) = '.' THEN "],
      ["substr(printf('%.9f', CAST(substr(", sql, ", 20, 10) AS REAL)), 2) "],
      "ELSE '.000000000' END END)"
    ]
  end

  # The text without its decimals. A reading without a zone has no use for an
  # offset, as in PostgreSQL.
  defp whole_seconds(:clock, sql),
    do: ["substr(", sql, ", 1, CASE WHEN substr(", sql, ", 17, 1) = ':' THEN 19 ELSE 16 END)"]

  defp whole_seconds(:instant, sql) do
    [
      ["CASE WHEN substr(", sql, ", 20, 1) = '.' THEN "],
      ["substr(", sql, ", 1, 19) || ltrim(substr(", sql, ", 21), ", @digits, ") "],
      ["ELSE ", sql, " END"]
    ]
  end

  @doc "The key of a value."
  @spec value(DateTime.t() | NaiveDateTime.t()) :: String.t()
  def value(%DateTime{} = value),
    do: value |> Selecto.Temporal.utc() |> DateTime.to_naive() |> value()

  def value(%NaiveDateTime{microsecond: {micros, _precision}} = value) do
    seconds = value |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_string()
    seconds <> "." <> (micros |> to_string() |> String.pad_leading(6, "0")) <> "000"
  end

  defp compare(%TimeText{kind: kind, expression: sql, operator: operator} = fragment) do
    compared = [key(kind, sql), " ", operator, " ", operands(operator, fragment.values)]
    days = if fragment.column?, do: days(kind, sql, operator, fragment.values), else: []

    [" (", Enum.map(days, &[&1, " AND "]), compared, ") "]
  end

  defp operands(operator, values) when operator in @lists,
    do: ["(", values |> Enum.map(&operand/1) |> Enum.intersperse(", "), ")"]

  defp operands(_operator, [value]), do: operand(value)

  defp operand(nil), do: "NULL"
  defp operand(value), do: {:param, value(value)}

  # The days that a time must be in, compared with the column itself, whose index
  # they use: every readable text begins with its day.
  defp days(kind, sql, operator, values) do
    case for(value <- values, value != nil, do: day(value)) do
      [] ->
        []

      days ->
        first = days |> Enum.min(Date) |> Date.add(-slack(kind))
        last = days |> Enum.max(Date) |> Date.add(1 + slack(kind))

        List.flatten([
          if(operator in @from and first.year in 0..9999,
            do: [{sql, ">=", first}],
            else: []
          ),
          if(operator in @to and last.year in 0..9999, do: [{sql, "<", last}], else: [])
        ])
        |> Enum.map(fn {sql, operator, day} ->
          [sql, " ", operator, " ", {:param, Date.to_iso8601(day)}]
        end)
    end
  end

  defp day(%DateTime{} = value), do: value |> Selecto.Temporal.utc() |> DateTime.to_date()
  defp day(%NaiveDateTime{} = value), do: NaiveDateTime.to_date(value)

  # An offset can put the text of an instant on the day before or after.
  defp slack(:instant), do: 1
  defp slack(:clock), do: 0

  # ':' sorts after every digit: the last day that SQLite knows has no next one.
  defp same_days(kind, sql, other) do
    day = ["substr(", other, ", 1, 10)"]
    {first, next} = if kind == :instant, do: {"'-1 day'", "'+2 days'"}, else: {nil, "'+1 day'"}
    first = if first, do: ["date(", day, ", ", first, ")"], else: day

    [
      [sql, " >= ifnull(", first, ", '')"],
      [" AND ", sql, " < ifnull(date(", day, ", ", next, "), ':')"]
    ]
  end

  @doc """
  A write's comparison of a column with a value or another column, as a read
  compares it: `{text, params}`, or nil when it is none of times.
  """
  @spec write_compare(term(), iodata(), String.t(), [term()], boolean()) ::
          {:ok, {String.t(), list()}} | :error | nil
  def write_compare(type, column, operator, values, column?) do
    with kind when kind != nil <- Kinds.type_kind(type),
         true <- Enum.all?(values, &time_value?/1) do
      times = Enum.map(values, &time/1)

      if :error in times do
        :error
      else
        {:ok,
         bind(
           compare(%TimeText{
             operation: :compare,
             kind: kind,
             expression: column,
             operator: operator,
             values: times,
             column?: column?
           })
         )}
      end
    else
      _other -> nil
    end
  end

  # A number is what an epoch column holds.
  defp time_value?(value), do: is_binary(value) or is_struct(value) or is_nil(value)

  defp time(nil), do: nil

  defp time(value) do
    case Selecto.Temporal.time(value) do
      {_kind, time} -> time
      :error -> :error
    end
  end

  defp bind(sql) do
    {text, params} =
      sql
      |> List.flatten()
      |> Enum.map_reduce([], fn
        {:param, value}, params -> {"?", [value | params]}
        piece, params -> {piece, params}
      end)

    {IO.iodata_to_binary(text), Enum.reverse(params)}
  end
end
