defmodule SelectoDBSQLite.TypedValue do
  @moduledoc false
  # SQLite keeps any text in a column of any type, so a write checks its values
  # against the domain's types itself.

  alias Selecto.DecimalText
  alias Selecto.Write.Error

  @datetimes ~w(naive_datetime utc_datetime datetime timestamp timestamptz)

  @doc "A type's name, the same for a type with and without microseconds."
  @spec kind(term()) :: String.t()
  def kind(type), do: type |> to_string() |> String.replace_suffix("_usec", "")

  @spec validate(term(), term(), term()) :: :ok | {:error, Error.t()}
  def validate(field, type, value) do
    if is_nil(value) or valid?(kind(type), value) do
      :ok
    else
      {:error,
       Error.new(:invalid_value, "the value is not one of the column's type",
         details: %{field: to_string(field), type: type}
       )}
    end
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

  def valid?(kind, value) when kind in ["decimal", "numeric"] and is_binary(value) do
    case DecimalText.parse(value, DecimalText.limits()) do
      {:ok, decimal} -> valid?(kind, decimal)
      :error -> false
    end
  end

  def valid?(kind, %Decimal{coef: coef}) when kind in ["decimal", "numeric"],
    do: is_integer(coef)

  def valid?(kind, value) when kind in ["integer", "bigint"] and is_binary(value),
    do: match?({_, ""}, Integer.parse(value))

  def valid?(_kind, _value), do: true
end
