defmodule SelectoDBSQLite.FtsQueryBoundaryTest do
  # Search text sits between the parentheses of a column restriction. Text that
  # closes them would search columns the caller may not see.
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.{Adapter, FtsIndex}

  @escape "zzz) OR ssn:(12*"

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(db) end)
    sql(db, "CREATE VIRTUAL TABLE people USING fts5(name, ssn)")
    sql(db, "INSERT INTO people VALUES ('Ada Lovelace', '123456789')")
    %{db: db}
  end

  test "unbalanced text is refused in every native mode" do
    for mode <- [:websearch, :boolean, nil],
        text <- [
          @escape,
          "a)",
          "(a",
          ")(",
          ~s("a),
          ~s("b" OR "c),
          ~S|"a"" ) OR ssn:(12*|,
          "a" <> <<0>> <> "b"
        ] do
      assert {:error, %Selecto.Error{type: :validation_error, details: details}} =
               FtsIndex.query(text, mode)

      assert details.unsupported_feature == :text_search
    end
  end

  test "balanced text still searches, and only the restricted columns", %{db: db} do
    for {text, count} <- [
          {"ada", 1},
          {"(ada OR grace) AND love*", 1},
          {~s("ada lovelace"), 1},
          {~S|")(" OR ada|, 1},
          {~s("a ""quoted"" word" OR ada), 1},
          {"123456789", 0},
          {"ssn:123456789", 0},
          {"zzz OR ssn:(12*)", 0}
        ] do
      assert {:ok, {:param, ^text} = query} = FtsIndex.query(text, :websearch)
      assert matches(db, query) == {:ok, count}, text
    end
  end

  test "the refused text would have read the other column", %{db: db} do
    assert matches(db, {:param, @escape}) == {:ok, 1}
  end

  defp matches(db, query) do
    {statement, params} =
      ["SELECT count(*) FROM people WHERE people MATCH ", FtsIndex.match_query(["name"], query)]
      |> List.flatten()
      |> Enum.map_reduce([], fn
        {:param, value}, params -> {"?", params ++ [value]}
        text, params -> {text, params}
      end)

    case Adapter.execute(db, IO.iodata_to_binary(statement), params, []) do
      {:ok, %{rows: [[count]]}} -> {:ok, count}
      error -> error
    end
  end

  defp sql(db, statement), do: assert({:ok, _} = Adapter.execute(db, statement, [], []))
end
