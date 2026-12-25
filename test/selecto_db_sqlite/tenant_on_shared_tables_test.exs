defmodule SelectoDBSQLite.TenantOnSharedTablesTest do
  use ExUnit.Case, async: true

  alias Selecto.Tenant
  alias SelectoDBSQLite.Adapter

  # A tenant has nothing to limit where every table of the domain is shared by all tenants.
  # Where one is a tenant's, or may be, a root that cannot carry the tenant is refused.
  setup_all do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for sql <- [
          "CREATE TABLE makers (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE products (id INTEGER PRIMARY KEY, maker_id INTEGER, name TEXT)",
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, product_id INTEGER, tenant_id INTEGER)",
          "INSERT INTO makers VALUES (1, 'Acme')",
          "INSERT INTO products VALUES (1, 1, 'pen'), (2, 1, 'ink')",
          "INSERT INTO orders VALUES (10, 1, 7), (11, 2, 8)"
        ],
        do: {:ok, _} = Adapter.execute(db, sql, [], [])

    on_exit(fn -> Adapter.disconnect(db) end)
    %{db: db}
  end

  defp table(name, fields, extra \\ %{}) do
    Map.merge(
      %{
        source_table: name,
        primary_key: :id,
        fields: fields,
        columns: Map.new(fields, &{&1, %{type: if(&1 == :name, do: :string, else: :integer)}}),
        associations: %{}
      },
      extra
    )
  end

  defp products(makers \\ [:id, :name]) do
    %{
      name: "Products",
      source:
        table("products", [:id, :maker_id, :name], %{
          associations: %{
            maker: %{queryable: :makers, field: :maker, owner_key: :maker_id, related_key: :id}
          }
        }),
      schemas: %{makers: table("makers", makers)},
      joins: %{maker: %{type: :left, name: "maker"}}
    }
  end

  defp orders,
    do: table("orders", [:id, :product_id, :tenant_id], %{tenant_field: :tenant_id})

  defp engine(db, domain),
    do: Selecto.configure!(domain, Selecto.Runtime.Context.new(Adapter, db), adapter: Adapter)

  defp rows(query, fields \\ ["name", "maker.name"]) do
    case query |> Selecto.select(fields) |> Selecto.order_by(["id"]) |> Selecto.execute() do
      {:ok, {rows, _columns, _aliases}} -> rows
      {:error, error} -> error.code || error.details[:code]
    end
  end

  @contexts [7, "7", %{tenant_id: 7}, %{tenant_id: 7, tenant_field: "org_id", required: true}]
  @all [["pen", "Acme"], ["ink", "Acme"]]

  test "a tenant is taken and changes no row", %{db: db} do
    for context <- @contexts do
      query = db |> engine(products()) |> Tenant.with_tenant(context)

      assert {context, rows(query)} == {context, @all}
      assert rows(Tenant.apply_tenant_scope(query)) == @all
      assert :ok = Tenant.validate_scope(query)
      assert {:ok, :not_required} = Tenant.tenant_boundary(query)
      assert {:ok, public} = Tenant.require_read_boundary(query)
      assert rows(public) == @all
      assert Tenant.attached_tenant_id(public) == Tenant.attached_tenant_id(query)
    end
  end

  test "it stays refused where a table is a tenant's or may be", %{db: db} do
    tenanted = put_in(products(), [:schemas, :orders], orders())

    for domain <- [tenanted, products([:id, :name, :tenant_id])] do
      query = db |> engine(domain) |> Tenant.with_tenant(%{tenant_id: 7})

      assert rows(query) == :missing_tenant_scope
      assert {:error, %{details: %{code: :missing_tenant_scope}}} = Tenant.tenant_boundary(query)

      assert_raise ArgumentError, ~r/tenant_field/, fn ->
        Tenant.with_tenant(engine(db, domain), 7)
      end
    end
  end

  test "the tenant still holds a nested query of a tenant's table", %{db: db} do
    nested = fn tenant ->
      orders =
        db
        |> engine(%{name: "Orders", source: orders(), schemas: %{}, joins: %{}})
        |> then(&if(tenant, do: Tenant.with_tenant(&1, tenant), else: &1))
        |> Selecto.select(["product_id"])

      db
      |> engine(products())
      |> Tenant.with_tenant(7)
      |> Selecto.filter({"id", {:subquery, :in, orders}})
      |> rows()
    end

    assert nested.(7) == [["pen", "Acme"]]

    for tenant <- [nil, 8] do
      refused =
        try do
          nested.(tenant)
        rescue
          error in Selecto.Builder.ScopeRefusal -> error.reason
        end

      assert refused in [:missing_tenant_scope, :tenant_scope_mismatch]
    end
  end
end
