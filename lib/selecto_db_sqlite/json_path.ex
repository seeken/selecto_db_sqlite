defmodule SelectoDBSQLite.JsonPath do
  @moduledoc false

  # SQL for a path into a JSON document. A number names an array element or an
  # object key, whichever the value there has, so SQLite looks at that value.

  @doc """
  The path as a text expression over `document`, which is valid JSON or NULL. It
  is NULL where a number meets a value that is neither an array nor an object.
  `quote` writes a segment as a text expression.
  """
  def sql(document, segments, quote), do: sql(document, segments, quote, "'$'")

  defp sql(_document, [], _quote, path), do: path

  defp sql(document, [segment | rest], quote, path) do
    key = ["'.\"' || ", quote.(segment), " || '\"'"]

    path =
      if number?(segment) do
        [
          ["(SELECT step.path || CASE json_type(", document, ", step.path)"],
          [" WHEN 'array' THEN '[", index(segment), "]' WHEN 'object' THEN ", key, " END"],
          [" FROM (SELECT ", path, " AS path) AS step)"]
        ]
      else
        [path, " || ", key]
      end

    sql(document, rest, quote, path)
  end

  # No array is longer than nine digits can say.
  defp number?(segment), do: text(segment) =~ ~r/\A[0-9]{1,9}\z/

  defp index(segment), do: segment |> text() |> String.to_integer() |> Integer.to_string()

  defp text({:param, segment}), do: segment
  defp text(segment), do: to_string(segment)
end
