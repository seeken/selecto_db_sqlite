defmodule SelectoDBSQLite.HostLimitedGraphTest do
  @moduledoc """
  What a host's limit on the root of a nested write does to the children.

  Order 1 and its line are acme's. Lines 2 and 3 also hang on order 1, but
  belong to another tenant, and line 4 belongs to the other tenant's order 2.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @children [
    [],
    [%{"id" => 1, "note" => "taken"}],
    [%{"id" => 2, "note" => "taken"}],
    [%{"note" => "new"}],
    %{"mode" => "delta", "create" => [%{"note" => "new"}]},
    %{"mode" => "delta", "update" => [%{"id" => 2, "note" => "taken"}]},
    %{"mode" => "delta", "delete" => [%{"id" => 2}]}
  ]
  @limit {"tenant_id", "acme"}

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)
    sql(db, "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id TEXT, note TEXT)")

    sql(
      db,
      "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id TEXT, note TEXT)"
    )

    sql(db, "INSERT INTO orders VALUES (1, 'acme', 'old'), (2, 'other', 'old')")

    sql(
      db,
      "INSERT INTO lines VALUES (1, 1, 'acme', 'old'), (2, 1, 'other', 'old'), " <>
        "(3, 1, 'other', 'old'), (4, 2, 'other', 'old')"
    )

    %{db: db}
  end

  for {name, limit} <- [
        require_tenant_filter:
          quote(do: &Selecto.Tenant.require_tenant_filter(&1, "tenant_id", "acme")),
        host_filter: quote(do: &Selecto.Tenant.host_filter(&1, {"tenant_id", "acme"})),
        mark_host_scope:
          quote(
            do:
              &(&1
                |> Selecto.filter({"tenant_id", "acme"})
                |> Selecto.Tenant.mark_host_scope())
          )
      ] do
    test "#{name} on a root without a tenant_field refuses children that declare one", %{db: db} do
      engine = unquote(limit).(engine(db, orders(lines(:tenant_id))))
      before = rows(db)

      for lines <- @children, write <- [:update, :insert] do
        assert {:error, %{type: :missing_tenant_scope, message: message, details: details}} =
                 write(engine, write, lines)

        assert %{code: :unbound_child_tenant, path: ["lines"], fields: ["tenant_id"]} = details
        assert message =~ "bind the tenant with Selecto.with_tenant(engine, %{tenant_id: id, "
        assert rows(db) == before
      end

      # Without children, and with children that nothing says have a tenant.
      assert {:ok, _result} = write(engine, :update, nil)

      engine = unquote(limit).(engine(db, orders(lines(nil))))
      assert {:ok, _result} = write(engine, :update, [%{"id" => 1, "note" => "new"}])
    end
  end

  test "each remedy that the refusal names limits the children", %{db: db} do
    declared = put_in(orders(lines(:tenant_id)), [:source, :tenant_field], :tenant_id)
    host = engine(db, orders(lines(:tenant_id))) |> Selecto.Tenant.require_tenant_filter(@limit)

    for {engine, opts} <- [
          {Selecto.Tenant.require_tenant_filter(engine(db, declared), @limit), []},
          {Selecto.with_tenant(engine(db, declared), "acme"), []},
          {engine(db, Map.put(declared, :required_filters, [@limit])), []},
          {host, [context: %{tenant_id: "acme"}]}
        ] do
      for lines <- Enum.drop(@children, 5) do
        assert {:error, %{type: :cardinality_mismatch}} = write(engine, :update, lines, opts)
      end

      assert {:ok, _result} = write(engine, :update, [%{"id" => 1, "note" => "new"}], opts)
      assert [[1, _, _, "new"], [2, _, _, "old"], [3, _, _, "old"], [4, _, _, "old"]] = rows(db)
      sql(db, "UPDATE lines SET note = 'old'")
    end
  end

  # The order names no tenant, so only its lines can be bound to the engine's; the
  # host limits the orders.
  test "an engine's tenant reaches the children of a root without one", %{db: db} do
    domain = orders(lines(:tenant_id))
    tenant = %{tenant_id: "acme", tenant_field: :tenant_id}
    bound = db |> engine(domain) |> Selecto.with_tenant(tenant)
    limited = Selecto.Tenant.host_filter(bound, {"tenant_id", "acme"})

    update =
      &(domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(%{"note" => "seen", "lines" => &1})
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(&2))

    # Nothing limits the orders themselves.
    assert {:error, %{type: :missing_tenant_scope}} = update.([], bound)

    for lines <- Enum.drop(@children, 5),
        do: assert({:error, %{type: :cardinality_mismatch}} = update.(lines, limited))

    assert {:ok, _result} = update.([], limited)
    assert [[2 | _], [3 | _], [4 | _]] = rows(db)

    other = Selecto.Tenant.host_filter(bound, {"tenant_id", "other"})
    write = domain |> SelectoUpdato.new() |> SelectoUpdato.update(%{"note" => "x", "lines" => []})

    # The host's limit on the orders leaves out the engine's tenant.
    assert {:error, %{code: :tenant_mismatch}} =
             write |> SelectoUpdato.filter({"id", 1}) |> SelectoUpdato.execute(other)
  end

  # The caller may know the limit and filter by it too.
  test "an equal filter on a guarding query leaves the host's limit on the children", %{db: db} do
    domain = put_in(orders(lines(:tenant_id)), [:source, :tenant_field], :tenant_id)
    unbound = engine(db, domain)

    for limit <- [
          &Selecto.Tenant.host_filter(&1, @limit),
          &Selecto.Tenant.require_tenant_filter(&1, @limit)
        ],
        lines <- [[], %{"mode" => "delta", "update" => [%{"id" => 2, "note" => "taken"}]}] do
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(%{"note" => "seen", "lines" => lines})
      |> SelectoUpdato.filter({"id", 1})
      |> SelectoUpdato.enforce_query(Selecto.filter(unbound, @limit))
      |> SelectoUpdato.execute(limit.(unbound))

      assert [[2, _, _, "old"], [3, _, _, "old"], [4, _, _, "old"]] =
               Enum.reject(rows(db), &(hd(&1) == 1))
    end
  end

  # The memo between them has no tenant column.
  test "a tenant and a limit hold below a child without a tenant", %{db: db} do
    memos =
      "memos"
      |> domain(%{id: :integer, order_id: :integer, note: :string})
      |> owning(lines(:tenant_id))

    sql(db, "CREATE TABLE memos (id INTEGER PRIMARY KEY, order_id INTEGER, note TEXT)")
    sql(db, "INSERT INTO memos VALUES (1, 1, 'old')")
    tenant = %{tenant_id: "acme", tenant_field: :tenant_id}

    for root <- [orders(memos), put_in(orders(memos), [:source, :tenant_field], :tenant_id)],
        bind <- [&Selecto.with_tenant(&1, tenant), &Selecto.Tenant.host_filter(&1, @limit)] do
      engine = db |> engine(root) |> bind.()

      for lines <- [[], [%{"id" => 1, "note" => "taken"}]] do
        root
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(%{
          "note" => "seen",
          "lines" => [%{"id" => 1, "note" => "seen", "lines" => lines}]
        })
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(engine)

        assert sql(db, "SELECT note FROM lines WHERE tenant_id <> 'acme' AND order_id = 1") ==
                 [["old"], ["old"]]
      end
    end
  end

  test "the required filters of a child's own domain limit the children below it", %{db: db} do
    sql(
      db,
      "CREATE TABLE memos (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id TEXT, note TEXT)"
    )

    sql(db, "CREATE TABLE pages (id INTEGER PRIMARY KEY, order_id INTEGER, note TEXT)")
    sql(db, "INSERT INTO memos VALUES (1, 1, 'acme', 'old')")
    sql(db, "INSERT INTO pages VALUES (1, 1, 'old')")

    memos = fn children, tenant_field, filter ->
      "memos"
      |> domain(%{id: :integer, order_id: :integer, tenant_id: :string, note: :string})
      |> owning(children)
      |> put_in([:source, :tenant_field], tenant_field)
      |> Map.put(:required_filters, [filter])
    end

    pages = domain("pages", %{id: :integer, order_id: :integer, note: :string})
    lines = lines(:tenant_id)
    row = &[%{"id" => 1, "note" => "seen", "lines" => &1}]
    both = {"tenant_id", {:in, ["acme", "other"]}}
    refused = {:missing_tenant_scope, :unbound_child_tenant}

    for {name, memos, wrap, expected} <- [
          {:own, memos.(lines, :tenant_id, @limit), row, :acme},
          {:two_below, memos.(owning(pages, lines), :tenant_id, @limit), &row.(row.(&1)), :acme},
          {:undeclared, memos.(lines, nil, @limit), row, refused}
        ],
        root <- [orders(memos), Map.put(orders(memos), :required_filters, [both])],
        root = put_in(root, [:source, :tenant_field], :tenant_id),
        {children, left} <- [
          {[], [2, 3, 4]},
          {[%{"id" => 2, "note" => "taken"}], :cardinality_mismatch}
        ] do
      sql(db, "DELETE FROM lines WHERE id = 1")
      sql(db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")

      result =
        root
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(%{"note" => "seen", "lines" => wrap.(children)})
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(engine(db, root))

      outcome =
        case result do
          {:ok, _result} -> List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))
          {:error, %{type: :missing_tenant_scope} = error} -> {error.type, error.code}
          {:error, error} -> error.type
        end

      assert {name, children, outcome} ==
               {name, children, if(expected == :acme, do: left, else: expected)}

      assert sql(db, "SELECT DISTINCT note FROM lines WHERE id > 1") == [["old"]]
    end
  end

  # Bound to acme, the memo has only acme's lines, whatever else its filters say.
  test "beside a bound tenant, other conditions of a child's domain refuse nothing", %{db: db} do
    sql(
      db,
      "CREATE TABLE memos (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id TEXT, note TEXT)"
    )

    sql(db, "INSERT INTO memos VALUES (1, 1, 'acme', 'old')")
    root = &put_in(orders(&1), [:source, :tenant_field], :tenant_id)

    memos = fn filter ->
      "memos"
      |> domain(%{id: :integer, order_id: :integer, tenant_id: :string, note: :string})
      |> owning(lines(:tenant_id))
      |> Map.put(:required_filters, [filter])
    end

    tenant = %{tenant_id: "acme", tenant_field: :tenant_id}
    rows = [%{"id" => 1, "note" => "seen", "lines" => []}]

    for filter <- [
          {"tenant_id", :not_null},
          {"tenant_id", {:!=, "zen"}},
          {"tenant_id", {:>, "a"}},
          {:or, [{"tenant_id", "acme"}, {"note", "old"}]}
        ] do
      sql(db, "DELETE FROM lines WHERE id = 1")
      sql(db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")
      domain = root.(memos.(filter))

      assert {:ok, _result} =
               domain
               |> SelectoUpdato.new()
               |> SelectoUpdato.update(%{"note" => "seen", "lines" => rows})
               |> SelectoUpdato.filter({"id", 1})
               |> SelectoUpdato.execute(db |> engine(domain) |> Selecto.with_tenant(tenant))

      assert List.flatten(sql(db, "SELECT id FROM lines ORDER BY id")) == [2, 3, 4]
    end

    # Unbound, the refusal names the memo's domain as where to declare the tenant.
    domain = root.(memos.(@limit))

    assert {:error, error} =
             domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.update(%{"note" => "seen", "lines" => rows})
             |> SelectoUpdato.filter({"id", 1})
             |> SelectoUpdato.execute(engine(db, domain))

    assert error.message =~ "the filters on memos"
    assert error.message =~ "tenant_field of the domain of memos"
  end

  # The engine that runs the write has no limit of its own.
  test "a limit on the write alone reaches its children", %{db: db} do
    domain = put_in(orders(lines(:tenant_id)), [:source, :tenant_field], :tenant_id)
    engine = engine(db, domain)
    changes = &%{"note" => "seen", "lines" => &1}

    for {name, write, opts} <- [
          {:host_filter, engine |> Selecto.Tenant.host_filter(@limit) |> Selecto.write(), []},
          {:required, engine |> Selecto.Tenant.require_tenant_filter(@limit) |> Selecto.write(),
           []},
          {:marked,
           engine
           |> Selecto.filter(@limit)
           |> Selecto.Tenant.mark_host_scope()
           |> Selecto.write(), []},
          {:tenant, SelectoUpdato.new(domain, tenant: %{tenant_id: "acme"}), []},
          {:context, SelectoUpdato.new(domain), [context: %{tenant_id: "acme"}]},
          {:context_tenant, SelectoUpdato.new(domain),
           [context: %{tenant: %{tenant_id: "acme"}}]},
          {:context_filters, SelectoUpdato.new(domain), [context: %{required_filters: [@limit]}]},
          {:filters, SelectoUpdato.new(domain), [required_filters: [@limit]]}
        ],
        {lines, kept} <- [
          {[], [2, 3, 4]},
          {[%{"id" => 1, "note" => "new"}], [1, 2, 3, 4]},
          {[%{"id" => 2, "note" => "taken"}], :refused},
          {%{"mode" => "delta", "delete" => [%{"id" => 2}]}, :refused}
        ] do
      sql(db, "DELETE FROM lines WHERE id = 1")
      sql(db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")

      result =
        write
        |> SelectoUpdato.update(changes.(lines))
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(engine, opts)

      ids = List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))
      kept? = match?({:ok, _result}, result) and ids == kept
      refused? = match?({:error, %{type: :cardinality_mismatch}}, result)

      assert {name, lines, if(kept == :refused, do: refused?, else: kept?), result} ==
               {name, lines, true, result}

      assert sql(db, "SELECT DISTINCT note FROM lines WHERE id > 1") == [["old"]]
    end
  end

  test "a root without a tenant hands the bound one to the column that it names", %{db: db} do
    sql(db, "ALTER TABLE lines ADD COLUMN site_id TEXT")
    sql(db, "CREATE TABLE memos (id INTEGER PRIMARY KEY, order_id INTEGER, note TEXT)")
    sql(db, "INSERT INTO memos VALUES (1, 1, 'old')")

    line = fn field ->
      field
      |> lines()
      |> put_in([:source, :columns, :site_id], %{type: :string})
      |> update_in([:source, :fields], &[:site_id | &1])
    end

    scoped =
      put_in(line.(:site_id), [:writes, :scope], %{tenant: %{field: :tenant_id, required: true}})

    memos = domain("memos", %{id: :integer, order_id: :integer, note: :string})

    for {name, line, field, deleted} <- [
          {:scoped, scoped, "tenant_id", [1]},
          {:site, line.(:site_id), "tenant_id", [1]},
          {:mirrored, line.(:tenant_id), "site_id", [1]},
          {:named, line.(:tenant_id), "tenant_id", [1, 2]},
          {:undeclared, line.(nil), "tenant_id", [1, 2]},
          {:undeclared, line.(nil), "site_id", [1, 3]}
        ],
        limit <- [nil, {"site_id", "acme"}],
        {domain, lines} <- [
          {orders(line), []},
          {orders(owning(memos, line)), [%{"id" => 1, "note" => "old", "lines" => []}]}
        ],
        route <- [:new, :write, :context] do
      sql(db, "DELETE FROM lines")

      sql(
        db,
        "INSERT INTO lines (id, order_id, tenant_id, site_id) VALUES (1, 1, 'acme', 'acme'), " <>
          "(2, 1, 'acme', 'other'), (3, 1, 'other', 'acme'), (4, 1, 'other', 'other')"
      )

      domain =
        if limit,
          do:
            update_in(
              domain,
              line_path(lines),
              &Map.put(&1, :required_filters, [limit])
            ),
          else: domain

      tenant = %{tenant_id: "acme", tenant_field: field}
      engine = engine(db, domain)
      bound = Selecto.with_tenant(engine, tenant)

      {write, engine, opts} =
        case route do
          :new -> {SelectoUpdato.new(domain), bound, []}
          :write -> {Selecto.write(bound), bound, []}
          :context -> {SelectoUpdato.new(domain), engine, [context: tenant]}
        end

      result =
        write
        |> SelectoUpdato.update(%{"note" => "seen", "lines" => lines})
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.execute(engine, opts)

      deleted = if limit, do: deleted -- [2], else: deleted
      left = List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))

      # The bound tenant limits no order, and nothing else does: it is refused.
      assert {name, field, limit, route, lines, {:error, [1, 2, 3, 4]}} ==
               {name, field, limit, route, lines, {elem(result, 0), left}}
    end
  end

  test "a tenant's required filter in any form limits the children by itself", %{db: db} do
    for filter <- [{"tenant_id", {:!=, "other"}}, {"tenant_id", {:<, "b"}}] do
      engine = engine(db, orders(lines(:tenant_id)))
      engine = Selecto.with_tenant(engine, %{required_filters: [filter]})
      assert {:ok, _result} = write(engine, :update, [])
      assert {filter, [[2], [3], [4]]} == {filter, sql(db, "SELECT id FROM lines ORDER BY id")}
      sql(db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")
    end
  end

  describe "a guarding query of another engine" do
    setup %{db: db} do
      domain = put_in(orders(lines(:tenant_id)), [:source, :tenant_field], :tenant_id)
      engine = engine(db, domain)

      %{
        domain: domain,
        engine: engine,
        guards: [
          bound: Selecto.with_tenant(engine, "acme"),
          required_by_tenant: Selecto.with_tenant(engine, %{required_filters: [@limit]}),
          host_filter: Selecto.Tenant.host_filter(engine, @limit),
          require_tenant_filter: Selecto.Tenant.require_tenant_filter(engine, @limit),
          marked: engine |> Selecto.filter(@limit) |> Selecto.Tenant.mark_host_scope()
        ]
      }
    end

    test "brings that engine's limits to the order and its lines", tags do
      for {name, guard} <- tags.guards do
        # Line 1 alone is acme's; order 2 is the other tenant's.
        assert {name, {:ok, _result}} = {name, guarded(tags, guard, 1, %{"lines" => []})}
        assert {name, ids(tags.db)} == {name, [2, 3, 4]}
        sql(tags.db, "UPDATE orders SET note = 'old'")

        for {id, changes} <- [
              {1, %{"lines" => [%{"id" => 2, "note" => "taken"}]}},
              {1, %{"lines" => %{"mode" => "delta", "delete" => [%{"id" => 2}]}}},
              {2, %{}},
              {2, %{"lines" => []}}
            ] do
          assert {name, changes, {:error, _error}} =
                   {name, changes, guarded(tags, guard, id, changes)}
        end

        assert {name, ids(tags.db)} == {name, [2, 3, 4]}

        assert sql(tags.db, "SELECT tenant_id, note FROM orders") == [
                 ["acme", "old"],
                 ["other", "old"]
               ]

        sql(tags.db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")
      end
    end

    test "keeps them beside another query, and as the host's scope", tags do
      for {name, guard} <- tags.guards,
          guards <- [
            [{guard, []}, {tags.engine, []}],
            [{tags.engine, []}, {guard, []}],
            [{guard, [host_scope: true]}],
            [{guard, [host_scope: true]}, {tags.engine, []}]
          ] do
        assert {name, guards, {:ok, _result}} =
                 {name, guards, guarded(tags, guards, 1, %{"lines" => []})}

        assert {name, guards, ids(tags.db)} == {name, guards, [2, 3, 4]}
        assert {name, {:error, _error}} = {name, guarded(tags, guards, 2, %{"lines" => []})}
        assert {name, ids(tags.db)} == {name, [2, 3, 4]}
        sql(tags.db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old')")
        sql(tags.db, "UPDATE orders SET note = 'old'")
      end
    end

    test "leaves a write that is bound to the same tenant as it was", tags do
      for {name, guard} <- tags.guards do
        bound = %{tags | engine: Selecto.with_tenant(tags.engine, "acme")}
        lines = [%{"id" => 1, "note" => "old"}, %{"note" => "new"}]
        assert {name, {:ok, _result}} = {name, guarded(bound, guard, 1, %{"lines" => lines})}

        assert [["acme"]] = sql(tags.db, "SELECT tenant_id FROM lines WHERE note = 'new'")
        sql(tags.db, "DELETE FROM lines WHERE note = 'new'")

        other = %{tags | engine: Selecto.with_tenant(tags.engine, "other")}
        assert {name, {:error, _error}} = {name, guarded(other, guard, 1, %{"lines" => []})}
        assert {name, ids(tags.db)} == {name, [1, 2, 3, 4]}
      end
    end

    test "is refused on another relation", %{db: db} = tags do
      guard = db |> engine(lines(:tenant_id)) |> Selecto.with_tenant("acme")

      assert {:error, %{code: :query_source_mismatch}} =
               guarded(tags, guard, 1, %{"lines" => []})

      assert ids(db) == [1, 2, 3, 4]
    end

    defp guarded(%{domain: domain, engine: engine}, guards, id, changes) do
      write =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(Map.put(changes, "note", "seen"))
        |> SelectoUpdato.filter({"id", id})

      guards = if is_list(guards), do: guards, else: [{guards, []}]

      guards
      |> Enum.reduce(write, fn {guard, opts}, write ->
        guard = Selecto.filter(guard, {"note", {:!=, "closed"}})
        SelectoUpdato.enforce_query(write, guard, opts)
      end)
      |> SelectoUpdato.execute(engine)
    end

    defp ids(db), do: List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))
  end

  test "a limit on another column than the tenant describes the order alone", %{db: db} do
    declared = put_in(orders(lines(:tenant_id)), [:source, :tenant_field], :tenant_id)

    for limit <- [{"note", {:!=, "closed"}}, {"id", {:>=, 1}}] do
      # An order that declares its tenant reaches only the lines of that tenant.
      engine = db |> engine(declared) |> Selecto.Tenant.host_filter(limit)
      foreign = [%{"id" => 2, "note" => "new"}]
      assert {:error, %{code: :cardinality_mismatch}} = write(engine, :update, foreign)
      assert {:ok, _result} = write(engine, :update, [%{"id" => 1, "note" => "old"}])
      assert [[1 | _], [2 | _], [3 | _], [4 | _]] = rows(db)

      engine = db |> engine(orders(lines(:tenant_id))) |> Selecto.Tenant.host_filter(limit)
      assert {:ok, _result} = write(engine, :update, [%{"id" => 2, "note" => "new"}])
      assert rows(db) == [[2, 1, "other", "new"], [4, 2, "other", "old"]]

      sql(db, "INSERT INTO lines VALUES (1, 1, 'acme', 'old'), (3, 1, 'other', 'old')")
      sql(db, "UPDATE lines SET note = 'old'")
    end

    # With the tenant bound, the same limit leaves the other tenant's lines.
    engine = db |> engine(declared) |> Selecto.with_tenant("acme")
    engine = Selecto.Tenant.host_filter(engine, {"note", {:!=, "closed"}})
    assert {:ok, _result} = write(engine, :update, [])
    assert [[2 | _], [3 | _], [4 | _]] = rows(db)
  end

  # The lines name their tenant org_id. Their domain leaves out tenant_id.
  test "a limit follows the tenant that each domain declares", %{db: db} do
    sql(db, "ALTER TABLE lines ADD COLUMN org_id TEXT")
    sql(db, "UPDATE lines SET org_id = tenant_id, tenant_id = 'carrier'")

    domain =
      :org_id
      |> lines()
      |> put_in([:source, :columns, :org_id], %{type: :string})
      |> update_in([:source, :columns], &Map.delete(&1, :tenant_id))
      |> update_in([:source, :fields], &[:org_id | List.delete(&1, :tenant_id)])
      |> update_in([:writes, :fields], &Map.delete(&1, :tenant_id))
      |> put_in([:writes, :fields, :org_id], %{insertable: true})
      |> orders()
      |> put_in([:source, :tenant_field], :tenant_id)

    for filter <- [@limit, {"tenant_id", {:in, ["acme", "another"]}}] do
      engine = db |> engine(domain) |> Selecto.Tenant.require_tenant_filter(filter)

      for lines <- [
            [%{"id" => 2, "note" => "taken"}],
            %{"mode" => "delta", "update" => [%{"id" => 2, "note" => "taken"}]},
            %{"mode" => "delta", "delete" => [%{"id" => 2}]}
          ] do
        assert {:error, %{type: :cardinality_mismatch}} = write(engine, :update, lines)
      end

      foreign = [%{"org_id" => "other", "note" => "new"}]
      assert {:error, %{code: :tenant_mismatch}} = write(engine, :update, foreign)
      own = [%{"id" => 1, "note" => "old"}, %{"org_id" => "acme", "note" => "new"}]
      assert {:ok, _result} = write(engine, :update, own)
      assert {:ok, _result} = write(engine, :update, [%{"id" => 1, "note" => "old"}])
      assert [[1 | _], [2 | _], [3 | _], [4 | _]] = rows(db)
    end
  end

  # The children have no tenant column, so the order says whose they are.
  test "no nested write reaches the child of another tenant's order", %{db: db} do
    domain =
      :tenant_id
      |> lines()
      |> update_in([:source], &Map.delete(&1, :tenant_field))
      |> update_in([:source, :columns], &Map.delete(&1, :tenant_id))
      |> update_in([:source, :fields], &List.delete(&1, :tenant_id))
      |> orders()
      |> put_in([:source, :tenant_field], :tenant_id)

    before = rows(db)

    for bind <- [
          &Selecto.with_tenant(&1, "acme"),
          &Selecto.Tenant.require_tenant_filter(&1, @limit)
        ],
        lines <- [
          [%{"id" => 4, "note" => "taken"}],
          %{"mode" => "delta", "create" => [%{"id" => 4, "note" => "taken"}]},
          %{"mode" => "delta", "update" => [%{"id" => 4, "note" => "taken"}]},
          %{"mode" => "delta", "delete" => [%{"id" => 4}]}
        ] do
      assert {:error, _error} = write(bind.(engine(db, domain)), :update, lines)
      assert {lines, rows(db)} == {lines, before}
    end

    for {ownership, code} <- [
          shared_association: :write_operation_not_enabled,
          join_association: :invalid_domain
        ] do
      engine =
        domain
        |> put_in([:writes, :relationships, :lines, :ownership], ownership)
        |> then(&Selecto.configure!(&1, db, adapter: Adapter, validate: false))
        |> Selecto.with_tenant("acme")

      assert {:error, %{type: ^code}} = write(engine, :update, [%{"id" => 4, "note" => "taken"}])
      assert {ownership, rows(db)} == {ownership, before}
    end
  end

  defp write(engine, operation, lines, opts \\ []) do
    changes = if lines, do: %{"note" => "seen", "lines" => lines}, else: %{"note" => "seen"}
    write = Selecto.write(engine)

    write =
      case operation do
        :update ->
          write |> SelectoUpdato.update(changes) |> SelectoUpdato.filter({"id", 1})

        :insert ->
          SelectoUpdato.insert(write, Map.merge(changes, %{"id" => 9, "tenant_id" => "acme"}))
      end

    SelectoUpdato.execute(write, engine, opts)
  end

  # The domain of the lines, below the orders or below their memos.
  defp line_path([]), do: [:writes, :relationships, :lines, :domain]
  defp line_path([_memo]), do: line_path([]) ++ line_path([])

  defp engine(db, domain), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp rows(db), do: sql(db, "SELECT * FROM lines ORDER BY id")

  defp orders(lines) do
    "orders"
    |> domain(%{id: :integer, tenant_id: :string, note: :string})
    |> owning(lines)
  end

  defp owning(parent, lines) do
    put_in(parent, [:writes, :relationships], %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update, :delete, :upsert],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        strategy: :sync,
        identity_fields: [:id],
        delete_missing: true,
        write: %{modes: [:full_set, :delta], create: true, update: true, delete: true}
      }
    })
  end

  defp lines(tenant_field) do
    domain =
      domain("lines", %{id: :integer, order_id: :integer, tenant_id: :string, note: :string})

    if tenant_field, do: put_in(domain, [:source, :tenant_field], tenant_field), else: domain
  end

  defp domain(table, types) do
    columns = Map.new(types, fn {name, type} -> {name, %{type: type}} end)
    enabled = %{enabled: true}

    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: enabled, update: enabled, delete: enabled},
        fields:
          Map.new(columns, fn {name, _} ->
            {name, %{insertable: true, updatable: name == :note}}
          end)
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
