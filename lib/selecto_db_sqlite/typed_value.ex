defmodule SelectoDBSQLite.TypedValue do
  @moduledoc false
  # SQLite keeps any text in a column of any type, so a write checks its values
  # against the domain's types itself.

  alias Selecto.DecimalText
  alias Selecto.SQL.ParamValues
  alias Selecto.Write.Error

  @integers ~w(integer bigint)
  @decimals ~w(decimal numeric)
  @numbers @integers ++ @decimals ++ ~w(float double real)
  @json ~w(json jsonb map)
  @datetimes ~w(naive_datetime utc_datetime datetime timestamp timestamptz)

  @doc "A type's name, the same for a type with and without microseconds."
  @spec kind(term()) :: String.t()
  def kind(type), do: type |> to_string() |> String.replace_suffix("_usec", "")

  @spec validate(term(), term(), term()) :: :ok | {:error, Error.t()}
  def validate(field, type, value) do
    if is_nil(value) or valid?(kind(type), value) do
      :ok
    else
      error(field, type)
    end
  end

  defp error(field, type) do
    {:error,
     Error.new(:invalid_value, "the value is not one of the column's type",
       details: %{field: to_string(field), type: type}
     )}
  end

  @spec valid?(String.t(), term()) :: boolean()
  def valid?("time", value) when is_binary(value), do: match?({:ok, _}, Time.from_iso8601(value))
  def valid?("time", value), do: is_struct(value, Time)

  def valid?("date", value) when is_binary(value), do: match?({:ok, _}, Date.from_iso8601(value))
  def valid?("date", value), do: is_struct(value, Date)

  def valid?(kind, value) when kind in @datetimes and is_binary(value),
    do: match?({:ok, _}, NaiveDateTime.from_iso8601(value))

  def valid?(kind, value) when kind in @datetimes,
    do: is_struct(value, NaiveDateTime) or is_struct(value, DateTime)

  def valid?(kind, value) when kind in @decimals and is_binary(value) do
    case DecimalText.parse(value, DecimalText.limits()) do
      {:ok, decimal} -> valid?(kind, decimal)
      :error -> false
    end
  end

  # One that SQLite's column holds, so neither an infinity nor a 0 in its place.
  def valid?(kind, %Decimal{} = decimal) when kind in @decimals,
    do: ParamValues.check(decimal, decimal: :double) == :ok

  def valid?(kind, value) when kind in @integers and is_binary(value),
    do: match?({_, ""}, Integer.parse(value))

  def valid?(kind, value) when kind in ["float", "double", "real"] and is_binary(value),
    do: match?({_, ""}, Float.parse(value))

  # Text such as "true" would stay text beside the 1 of a boolean.
  def valid?("boolean", value) when is_binary(value), do: value in ["0", "1"]

  def valid?("boolean", value) when is_number(value) or is_struct(value, Decimal),
    do: number_in?(value, [0, 1])

  def valid?("boolean", value), do: is_boolean(value)

  def valid?(kind, value) when kind in @integers and is_float(value), do: trunc(value) == value

  def valid?(kind, %Decimal{} = value) when kind in @integers,
    do: ParamValues.check(value, decimal: :double) == :ok and Decimal.integer?(value)

  def valid?(kind, value) when kind in @numbers and not is_binary(value),
    do: is_number(value) or is_boolean(value) or is_struct(value, Decimal)

  def valid?("uuid", value), do: is_binary(value)

  def valid?(_kind, _value), do: true

  defp number_in?(%Decimal{} = value, numbers),
    do: Enum.any?(numbers, &Decimal.equal?(value, &1))

  defp number_in?(value, numbers), do: Enum.any?(numbers, &(&1 == value))

  @doc """
  The value as SQLite stores it: a map or list, and any value of a JSON column, as
  JSON text. Text is a JSON string, also when it reads as JSON.
  """
  @spec stored(term(), term(), term()) :: {:ok, term()} | {:error, Error.t()}
  def stored(field, type, value) do
    if json?(type, value) do
      case Jason.encode(value) do
        {:ok, json} -> {:ok, json}
        {:error, _reason} -> error(field, type)
      end
    else
      {:ok, value}
    end
  rescue
    Protocol.UndefinedError -> error(field, type)
  end

  defp json?(_type, nil), do: false

  # A scalar column has refused a map or list before, so its type need not be known.
  defp json?(_type, value) when is_list(value) or (is_map(value) and not is_struct(value)),
    do: true

  defp json?(type, _value) when is_atom(type) or is_binary(type), do: kind(type) in @json
  defp json?(_type, _value), do: false
end
