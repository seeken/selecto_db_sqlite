Code.require_file("test/support/refused_domains.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBSQLite.RecursiveMemberTenantTest do
  use ExUnit.Case, async: true

  alias SelectoTest.RefusedDomains
  alias SelectoDBSQLite.Adapter

  # The two queries of a recursive member read one table, and their rows end up in one
  # result. Row 1 of tenant 7 has a child of tenant 8, and row 4 of tenant 8 has a child of
  # tenant 7, so a limit on one of the two is not a limit on the answer.
  setup_all do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for sql <- [
          "CREATE TABLE products (id INTEGER PRIMARY KEY)",
          "CREATE TABLE nodes (id INTEGER PRIMARY KEY, parent_id INTEGER, tenant_id INTEGER)",
          "INSERT INTO products VALUES (1),(2),(3),(4),(5),(6)",
          "INSERT INTO nodes VALUES (1,NULL,7),(2,1,8),(3,1,7),(4,NULL,8),(5,4,7),(6,4,8)"
        ],
        do: {:ok, _} = Adapter.execute(db, sql, [], [])

    on_exit(fn -> Adapter.disconnect(db) end)
    %{db: db}
  end

  @nodes %{
    source_table: "nodes",
    primary_key: :id,
    tenant_field: :tenant_id,
    fields: [:id, :parent_id, :tenant_id],
    columns: %{
      id: %{type: :integer},
      parent_id: %{type: :integer},
      tenant_id: %{type: :integer}
    },
    associations: %{}
  }
  @products %{
    source_table: "products",
    primary_key: :id,
    fields: [:id],
    columns: %{id: %{type: :integer}},
    associations: %{}
  }

  defp trees(db, root, base, step) do
    arm = fn
      nil -> %{select: ["id"]}
      filter -> %{select: ["id"], filter: filter}
    end

    # From a table that all tenants share to one of a tenant: that does not load.
    configure =
      if root == @products, do: &RefusedDomains.refused!/3, else: &Selecto.configure!/3

    configure.(
      %{
        name: "Trees",
        source: root,
        schemas: %{nodes: @nodes},
        joins: %{},
        query_members: %{
          ctes: %{
            tree: %{
              kind: :recursive,
              source: :nodes,
              base: arm.(base),
              step: arm.(step),
              step_join: %{owner_key: :parent_id, related_key: :id},
              join: %{owner_key: :id, related_key: :id, type: :inner}
            }
          }
        }
      },
      Selecto.Runtime.Context.new(Adapter, db),
      adapter: Adapter
    )
  end

  defp read(query) do
    query
    |> Selecto.with_cte(:tree)
    |> Selecto.select(["tree.id"])
    |> Selecto.execute()
    |> case do
      {:ok, {rows, _columns, _aliases}} -> rows |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.sort()
      {:error, error} -> error.code
    end
  end

  defp tenant(nil), do: nil
  defp tenant(id), do: ["eq", "tenant_id", id]

  test "a limit in one of the two queries only is refused", %{db: db} do
    for {base, step, want} <- [
          {nil, nil, [1, 2, 3, 4, 5, 6]},
          {7, 7, [1, 3, 5]},
          {7, nil, :missing_tenant_scope},
          {nil, 7, :missing_tenant_scope},
          {7, 8, :tenant_scope_mismatch},
          {8, 7, :tenant_scope_mismatch}
        ],
        root <- [@products, @nodes] do
      query = trees(db, root, tenant(base), tenant(step))
      name = "#{root.source_table}: #{inspect(base)} and #{inspect(step)}"

      # Joined to the rows of a tenant's table, the member has to be held to their tenant.
      want = if root == @nodes, do: :missing_tenant_scope, else: want
      assert {name, read(query)} == {name, want}

      if root == @nodes do
        seen = query |> Selecto.with_tenant(7) |> Selecto.apply_tenant_scope() |> read()

        assert seen == :missing_tenant_scope or seen -- [1, 3, 5] == [],
               "#{name}: tenant 7 read #{inspect(seen)}"
      end

      public =
        with {:ok, query} <- Selecto.Tenant.require_read_boundary(query), do: read(query)

      assert public == :missing_tenant_scope or
               match?({:error, %Selecto.Error{code: :missing_tenant_scope}}, public)
    end
  end

  test "limits are compared as the ids they admit", %{db: db} do
    for {base, step, want} <- [
          {["in", "tenant_id", [7, 8]], ["in", "tenant_id", [8, 7]], [1, 2, 3, 4, 5, 6]},
          {["in", "tenant_id", [7, 8]], ["eq", "tenant_id", 7], :tenant_scope_mismatch},
          {["eq", "tenant_id", 7], ["and", [["gt", "id", 0], ["eq", "tenant_id", 7]]], [1, 3, 5]},
          {["gt", "tenant_id", 7], ["gt", "tenant_id", 7], [2, 4, 6]},
          {["gt", "tenant_id", 7], ["eq", "tenant_id", 8], :missing_tenant_scope},
          {["or", [["eq", "tenant_id", 7], ["gt", "id", 0]]], nil, :missing_tenant_scope},
          {["gt", "id", 1], nil, [2, 3, 4, 5, 6]}
        ] do
      assert {base, step, read(trees(db, @products, base, step))} == {base, step, want}
    end
  end
end
