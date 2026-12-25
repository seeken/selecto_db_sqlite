defmodule SelectoDBSQLite.NestedWriteTenantTest do
  @moduledoc """
  A nested write touches only the rows of its tenant and site, compared as they
  are stored, when the column's collation takes other spellings as equal.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # Each spelling equals "acme" under one of the collations.
  @others [{"NOCASE", "ACME"}, {"RTRIM", "acme "}]

  for {collation, other} <- @others do
    describe "COLLATE #{collation}" do
      @describetag collation: collation, other: other

      setup %{collation: collation}, do: %{db: open(collation)}

      test "a sync deletes none of another tenant's children", %{db: db, other: other} do
        for lines <- [
              [],
              [%{"id" => 1, "note" => "kept"}],
              [%{"note" => "new"}],
              [%{"id" => 2, "note" => "kept"}, %{"note" => "new"}]
            ] do
          reset(db, "lines", [{1, "acme"}, {2, "acme"}, {3, other}])

          assert {:ok, _result} = update(engine(db, tenant_domain()), %{"lines" => lines})
          assert {lines, rows(db, "lines", other)} == {lines, [[3, "old"]]}

          kept = for %{"id" => id} <- lines, do: id
          assert {lines, [1, 2] -- deleted(db)} == {lines, kept}
        end
      end

      test "a sync of a child's children deletes none of another tenant's", %{
        db: db,
        other: other
      } do
        reset(db, "lines", [{1, "acme"}])
        reset(db, "parts", [{1, "acme"}, {2, other}])

        assert {:ok, _result} =
                 update(engine(db, tenant_domain()), %{
                   "lines" => [%{"id" => 1, "note" => "kept", "parts" => []}]
                 })

        assert sql(db, "SELECT id FROM parts") == [[2]]
      end

      test "the required filters of a context limit the children alike", %{db: db, other: other} do
        for context <- [
              %{required_filters: [{"site_id", "acme"}]},
              %{tenant_id: "acme", required_filters: [{"site_id", "acme"}]},
              %{tenant: %{tenant_id: "acme", required_filters: [{"site_id", "acme"}]}}
            ],
            outside <- [other, "another"],
            {lines, kept} <- [
              {[], [2]},
              {[%{"id" => 1, "note" => "kept"}], [1, 2]},
              {%{"mode" => "delta", "delete" => [%{"id" => 2}]}, :refused},
              {%{"mode" => "delta", "update" => [%{"id" => 2, "note" => "taken"}]}, :refused}
            ] do
          sql(db, "DELETE FROM lines")

          sql(
            db,
            "INSERT INTO lines VALUES (1, 1, 'acme', 'acme', 'old'), " <>
              "(2, 1, 'acme', '#{outside}', 'old')"
          )

          result = update(engine(db, tenant_domain()), %{"lines" => lines}, context: context)
          ids = List.flatten(sql(db, "SELECT id FROM lines"))

          if kept == :refused do
            assert {:error, %{type: :cardinality_mismatch}} = result
            assert {context, lines, ids} == {context, lines, [1, 2]}
          else
            assert {:ok, _result} = result
            assert {context, lines, ids} == {context, lines, kept}
          end

          assert sql(db, "SELECT note FROM lines WHERE id = 2") == [["old"]]
        end
      end

      test "checks of a collection count none of another tenant's children", %{
        db: db,
        other: other
      } do
        create = %{"mode" => "delta", "create" => [%{"tenant_id" => "acme", "note" => "new"}]}
        delete = %{"mode" => "delta", "delete" => [%{"id" => 1}]}

        for {checks, attrs, allowed?} <- [
              {%{rules: [[count: [max: 2]]]}, create, true},
              {%{rules: [[count: [max: 1]]]}, create, false},
              {%{write: %{max_items: 2}}, create, true},
              {%{write: %{max_items: 1}}, create, false},
              {%{write: %{min_items: 1}}, create, true},
              {%{write: %{min_items: 1}}, delete, false},
              {%{write: %{unique_by: [[:note]]}}, create, true}
            ] do
          reset(db, "lines", [{1, "acme"}, {2, other}, {3, other}])

          domain =
            update_in(tenant_domain(), [:writes, :relationships, :lines], fn lines ->
              Map.merge(lines, checks, fn :write, old, new -> Map.merge(old, new) end)
            end)

          result = update(engine(db, domain), %{"lines" => attrs})
          expected = if allowed?, do: :ok, else: :violation
          assert {checks, attrs, outcome(result)} == {checks, attrs, expected}
          assert rows(db, "lines", other) == [[2, "old"], [3, "old"]]
        end
      end

      test "a required filter of the child's domain limits it alike", %{db: db, other: other} do
        sql(
          db,
          "INSERT INTO lines (id, parent_id, tenant_id, site_id) VALUES (1, 1, 'acme', 'acme')"
        )

        sql(
          db,
          "INSERT INTO lines (id, parent_id, tenant_id, site_id) VALUES (2, 1, 'acme', '#{other}')"
        )

        domain =
          put_in(
            tenant_domain(),
            [:writes, :relationships, :lines, :domain, :required_filters],
            [{"site_id", "acme"}]
          )

        assert {:ok, _result} = update(engine(db, domain), %{"lines" => []})
        assert sql(db, "SELECT id FROM lines") == [[2]]
      end

      # The child has a tenant column of its own and the parent's too.
      test "the parent's tenant and site columns limit children that declare another", %{
        db: db,
        other: other
      } do
        for {domain, column} <- [
              {child_tenant(tenant_domain(), :site_id), "tenant_id"},
              {site_domain(), "site_id"}
            ],
            lines <- [
              [],
              %{"mode" => "delta", "update" => [%{"id" => 2, "note" => "taken"}]},
              %{"mode" => "delta", "delete" => [%{"id" => 2}]}
            ] do
          sql(db, "DELETE FROM lines")

          for {id, value} <- [{1, "acme"}, {2, other}] do
            sql(
              db,
              "INSERT INTO lines (id, parent_id, tenant_id, site_id, note) " <>
                "VALUES (#{id}, 1, 'acme', 'acme', 'old')"
            )

            sql(db, "UPDATE lines SET #{column} = '#{value}' WHERE id = #{id}")
          end

          result = update(engine(db, domain), %{"lines" => lines})

          if lines == [],
            do: assert({:ok, _result} = result),
            else: assert({:error, %{type: :cardinality_mismatch}} = result)

          assert {column, lines, sql(db, "SELECT id, note FROM lines WHERE id = 2")} ==
                   {column, lines, [[2, "old"]]}
        end
      end
    end
  end

  # Line 1 is acme's at site S1. Each other line differs in the tenant, the
  # site or both, and all hang on acme's order 1.
  describe "with a tenant and a site" do
    setup do
      db = open("BINARY")
      sql(db, "UPDATE orders SET site_id = 'S1'")
      %{db: db}
    end

    for {limit, scopes} <- [
          # A host's tenant filters name the site themselves.
          with_tenant: [[], ["orders"], ["lines"], ["orders", "lines"]],
          context: [[], ["orders"], ["lines"], ["orders", "lines"]],
          option: [[], ["orders"], ["lines"], ["orders", "lines"]],
          require_tenant_filter: [[], ["orders"], ["lines"], ["orders", "lines"]],
          # A domain's filters are the site's where the order is written under it.
          domain: [["orders"], ["orders", "lines"]]
        ] do
      test "a site from #{limit} limits every nested write with the tenant", %{db: db} do
        for scoped <- unquote(scopes) do
          {engine, opts} = limited(unquote(limit), two_column_domain(scoped), db)

          for {lines, expected} <- [
                {[], [2, 3, 4]},
                {[%{"id" => 1, "note" => "kept"}], [1, 2, 3, 4]},
                {[%{"site_id" => "S1", "note" => "new"}], [2, 3, 4, 5]}
              ] do
            reset_sites(db)
            assert {:ok, _result} = update(engine, %{"lines" => lines}, opts)
            ids = List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))
            assert {scoped, lines, ids} == {scoped, lines, expected}
            assert_others_kept(db)
          end

          for id <- [2, 3, 4],
              lines <- [
                [%{"id" => id, "note" => "taken"}],
                %{"mode" => "delta", "update" => [%{"id" => id, "note" => "taken"}]},
                %{"mode" => "delta", "upsert" => [%{"id" => id, "note" => "taken"}]},
                %{"mode" => "delta", "delete" => [%{"id" => id}]}
              ] do
            reset_sites(db)
            result = update(engine, %{"lines" => lines}, opts)
            assert {scoped, lines, elem(result, 0)} == {scoped, lines, :error}
            assert_others_kept(db)
          end
        end
      end
    end

    for {name, filter} <- [
          equal: {"site_id", "S1"},
          eq: {"site_id", {:eq, "S1"}},
          in: {"site_id", {:in, ["S1", "S9"]}},
          list: {"site_id", ["S1", "S9"]},
          unequal: {"site_id", {:!=, "S2"}},
          less: {"site_id", {:<, "S2"}},
          between: {"site_id", {:between, "S0", "S1"}},
          not_null: {:and, [{"site_id", :not_null}, {"site_id", "S1"}]},
          and: {:and, [{"site_id", "S1"}, {"tenant_id", "acme"}]},
          or: {:or, [{"site_id", "S1"}, {"site_id", "S9"}]},
          not: {:not, {"site_id", "S2"}}
        ] do
      @tag filter: filter
      test "with_tenant takes a filter of the form #{name}", %{db: db, filter: filter} do
        context = %{tenant_id: "acme", required_filters: [filter]}
        line = line_domain() |> configure(db) |> Selecto.with_tenant(context)
        order = tenant_domain() |> configure(db) |> Selecto.with_tenant(context)
        change = &(line |> Selecto.write() |> SelectoUpdato.update(%{"note" => "new"}) |> id(&1))
        delete = &(line |> Selecto.write() |> SelectoUpdato.delete() |> id(&1))
        insert = &(line |> Selecto.write() |> SelectoUpdato.insert(new_line(&1, &2)))

        reset_sites(db)
        assert {:ok, _} = SelectoUpdato.execute(change.(1))
        assert {:ok, _} = update(order, %{"lines" => [%{"id" => 1, "note" => "nested"}]})
        assert sql(db, "SELECT note FROM lines WHERE id = 1") == [["nested"]]
        assert {:ok, _} = SelectoUpdato.execute(delete.(1))
        assert {:ok, _} = SelectoUpdato.execute(insert.(8, "S1"))
        assert {:ok, _} = update(order, %{"lines" => [%{"site_id" => "S1", "note" => "new"}]})
        assert sql(db, "SELECT COUNT(*) FROM lines") == [[4]]
        assert {:ok, _} = update(order, %{"lines" => []})

        for id <- [2, 3, 4] do
          assert {:error, _} = SelectoUpdato.execute(change.(id))
          assert {:error, _} = SelectoUpdato.execute(delete.(id))

          for operation <- ["update", "delete"] do
            delta = %{"mode" => "delta", operation => [%{"id" => id, "note" => "taken"}]}
            assert {:error, _} = update(order, %{"lines" => delta})
          end
        end

        assert {:error, _} = SelectoUpdato.execute(insert.(9, "S2"))
        assert {:error, _} = update(order, %{"lines" => [%{"site_id" => "S2", "note" => "new"}]})
        assert sql(db, "SELECT COUNT(*) FROM lines") == [[3]]
        assert_others_kept(db)
      end

      @tag filter: filter
      test "a batch and a direct write keep to the form #{name}", %{db: db, filter: filter} do
        context = %{tenant_id: "acme", required_filters: [filter]}
        line = line_domain() |> configure(db) |> Selecto.with_tenant(context)
        batch = &SelectoUpdato.Multi.run(&1.(SelectoUpdato.multi()), line)

        change = fn id ->
          options = [filters: [{"id", id}], changes: %{"note" => "new"}]
          batch.(&SelectoUpdato.multi_update(&1, :line, line_domain(), options))
        end

        insert = fn id, site ->
          batch.(&SelectoUpdato.multi_insert(&1, :line, line_domain(), new_line(id, site)))
        end

        direct = fn id ->
          command = %{
            "relation" => "root",
            "operation" => "update",
            "assignments" => %{"note" => "direct"},
            "predicate" => %{"field" => "id", "op" => "eq", "value" => id}
          }

          options = [tenant: %{tenant_id: "acme"}]
          SelectoUpdato.DirectWrite.execute(line_domain(), line, command, options)
        end

        reset_sites(db)
        assert {:ok, _} = change.(1)
        assert sql(db, "SELECT note FROM lines WHERE id = 1") == [["new"]]
        assert {:ok, _} = direct.(1)
        assert sql(db, "SELECT note FROM lines WHERE id = 1") == [["direct"]]
        assert {:ok, _} = insert.(8, "S1")

        for id <- [2, 3, 4], write <- [change, direct], do: assert({:error, _} = write.(id))
        assert {:error, _} = insert.(9, "S2")
        assert sql(db, "SELECT COUNT(*) FROM lines") == [[5]]
        assert_others_kept(db)
      end
    end

    test "a child can't make its tenant optional", %{db: db} do
      path = [:writes, :relationships, :lines, :domain, :writes, :scope, :tenant, :required]
      engine = tenant_domain() |> put_in(path, false) |> configure(db)

      for engine <- [engine, Selecto.with_tenant(engine, "acme")] do
        reset_sites(db)
        assert {:error, _error} = update(engine, %{"lines" => []})
        assert sql(db, "SELECT count(*) FROM lines") == [[4]]
      end
    end

    # Two of the order's four lines are the tenant's, one of them at S1.
    test "checks of the collection see only the tenant's children" do
      db = open("BINARY")
      new = &%{"tenant_id" => "acme", "site_id" => &1, "note" => "new"}
      create = %{"mode" => "delta", "create" => [new.("S3")]}
      same = %{"mode" => "delta", "create" => [new.("S1")]}
      delete = %{"mode" => "delta", "delete" => [%{"id" => 2}]}
      site = %{tenant_id: "acme", required_filters: [{"site_id", "S1"}]}

      for {limit, tenant} <- tenant_limits(site),
          {^tenant, checks, attrs, allowed?} <- [
            {"acme", %{rules: [[count: [max: 3]]]}, %{"lines" => create}, true},
            {"acme", %{rules: [[count: [max: 2]]]}, %{"lines" => create}, false},
            {"acme", %{write: %{max_items: 3}}, %{"lines" => create}, true},
            {"acme", %{write: %{max_items: 2}}, %{"lines" => create}, false},
            {"acme", %{write: %{min_items: 1}}, %{"lines" => delete}, true},
            {"acme", %{write: %{min_items: 2}}, %{"lines" => delete}, false},
            {"acme", %{write: %{unique_by: [[:site_id]]}}, %{"lines" => create}, true},
            {"acme", %{write: %{unique_by: [[:site_id]]}}, %{"lines" => same}, false},
            {site, %{write: %{max_items: 2}}, %{"lines" => same}, true},
            {site, %{write: %{max_items: 1}}, %{"lines" => same}, false}
          ] do
        domain =
          update_in(tenant_domain(), [:writes, :relationships, :lines], fn lines ->
            Map.merge(lines, checks, fn :write, declared, added -> Map.merge(declared, added) end)
          end)

        reset_sites(db)
        sql(db, "UPDATE orders SET site_id = 'S1'")
        engine = domain |> unscoped(limit) |> configure(db) |> limit(limit, tenant)
        result = update(engine, attrs)

        assert {limit, checks, attrs, outcome(result)} ==
                 {limit, checks, attrs, if(allowed?, do: :ok, else: :violation)}
      end
    end

    # The same four rows as parts of a line that is updated without naming them.
    test "checks of an omitted collection see only the tenant's children" do
      db = open("BINARY")
      site = %{tenant_id: "acme", required_filters: [{"site_id", "S1"}]}
      lines = %{"mode" => "delta", "update" => [%{"id" => 1, "note" => "new"}]}
      path = [:writes, :relationships, :lines, :domain, :writes, :relationships, :parts, :write]

      for {limit, tenant} <- tenant_limits(site),
          {^tenant, bounds, expected} <- [
            {"acme", %{max_items: 2}, :ok},
            {"acme", %{max_items: 1}, :violation},
            {site, %{max_items: 1}, :ok},
            {site, %{min_items: 2}, :violation}
          ] do
        sql(db, "DELETE FROM parts")
        reset_sites(db)
        sql(db, "UPDATE orders SET site_id = 'S1'")
        sql(db, "INSERT INTO parts SELECT * FROM lines")

        result =
          tenant_domain()
          |> update_in(path, &Map.merge(&1 || %{}, bounds))
          |> unscoped(limit)
          |> configure(db)
          |> limit(limit, tenant)
          |> update(%{"lines" => lines})

        assert {limit, bounds, outcome(result)} == {limit, bounds, expected}
      end
    end

    test "a new child names the site of the filters", %{db: db} do
      for limit <- [:with_tenant, :context, :option],
          {child, code} <- [
            {%{"note" => "new"}, :query_rule_not_evaluable},
            {%{"site_id" => "S2", "note" => "new"}, :query_rule_violation}
          ] do
        {engine, opts} = limited(limit, two_column_domain([]), db)
        reset_sites(db)

        assert {:error, %{code: ^code}} = update(engine, %{"lines" => [child]}, opts)
        assert sql(db, "SELECT COUNT(*) FROM lines") == [[4]]
      end
    end

    test "with_tenant's filters refuse children without their column", %{db: db} do
      domain =
        update_in(
          two_column_domain([]),
          [:writes, :relationships, :lines, :domain],
          &without_site/1
        )

      engine =
        domain
        |> configure(db)
        |> Selecto.with_tenant(%{tenant_id: "acme", required_filters: [{"site_id", "S1"}]})

      reset_sites(db)

      for lines <- [[], [%{"id" => 1, "note" => "kept"}], [%{"note" => "new"}]] do
        assert {:error, %{type: :missing_tenant_scope, details: details}} =
                 update(engine, %{"lines" => lines})

        assert %{code: :trusted_scope_unbound_child, fields: ["site_id"]} = details
      end

      assert sql(db, "SELECT COUNT(*) FROM lines") == [[4]]
    end
  end

  describe "a root and lines that declare different tenant fields" do
    setup do
      db = open("BINARY")
      sql(db, "UPDATE orders SET site_id = 'acme'")
      %{db: db}
    end

    test "a limit on the root's reaches the columns that a bound tenant does", %{db: db} do
      for field <- [:site_id, :tenant_id, nil], change <- ["update", "delete"] do
        engine = declared(:tenant_id, field) |> configure(db)
        bound = reached(db, Selecto.with_tenant(engine, "acme"), change)
        assert {field, bound} == {field, if(field == :site_id, do: [1], else: [1, 2])}

        for limit <- [:host_filter, :require_tenant_filter, :mark_host_scope],
            value <- ["acme", {:in, ["acme", "another"]}, {:!=, "beta"}] do
          limited = limit(engine, limit, {"tenant_id", value})

          assert {field, limit, value, reached(db, limited, change)} ==
                   {field, limit, value, bound}

          reset_lines(db)
          assert {:ok, _result} = limited |> update(%{"lines" => []})

          assert {field, limit, value, line_ids(db)} ==
                   {field, limit, value, [1, 2, 3, 4] -- bound}
        end
      end
    end

    test "a limit on the lines' alone is refused", %{db: db} do
      engine = declared(:site_id, :tenant_id) |> configure(db)

      for limit <- [:host_filter, :mark_host_scope],
          value <- ["acme", {:in, ["acme", "another"]}, {:!=, "beta"}] do
        limited = limit(engine, limit, {"tenant_id", value})

        for lines <- [
              [],
              %{"mode" => "delta", "update" => [%{"id" => 3, "note" => "taken"}]},
              %{"mode" => "delta", "delete" => [%{"id" => 3}]}
            ] do
          reset_lines(db)
          assert {:error, %{code: :unbound_child_tenant}} = limited |> update(%{"lines" => lines})
          assert line_ids(db) == [1, 2, 3, 4]
        end

        # Beside a limit on the root's own, which the lines take on theirs.
        settled = limit(limited, limit, {"site_id", "acme"})
        assert reached(db, settled, "update") == if(value == {:!=, "beta"}, do: [], else: [1])
        unsettled = limit(limited, limit, {"site_id", {:!=, "another"}})
        assert reached(db, unsettled, "update") == []
      end

      # This one limits each child that has the column.
      limited = Selecto.Tenant.require_tenant_filter(engine, {"tenant_id", "acme"})
      assert reached(db, limited, "update") == [1, 2]
    end

    # The lines take the ids of the root's own column, which the host's limit on
    # theirs has to allow.
    test "the ids of the root's tenant have to lie within the limit", %{db: db} do
      engine = declared(:site_id, :tenant_id) |> configure(db)

      held = [
        {"acme", &Selecto.with_tenant(&1, "acme")},
        {"acme", &Selecto.Tenant.host_filter(&1, {"site_id", "acme"})},
        {"acme", &Selecto.Tenant.require_tenant_filter(&1, {"site_id", "acme"})},
        {:both, &Selecto.Tenant.host_filter(&1, {"site_id", {:in, ["acme", "beta"]}})}
      ]

      for {ids, hold} <- held,
          limit <- [:host_filter, :require_tenant_filter, :mark_host_scope],
          {value, allowed} <- [
            {"acme", ["acme"]},
            {{:in, ["acme", "beta"]}, ["acme", :both]},
            {"beta", []},
            {{:!=, "beta"}, []},
            {{:>=, "acme"}, []}
          ] do
        reset_lines(db)

        result =
          engine |> hold.() |> limit(limit, {"tenant_id", value}) |> update(%{"lines" => []})

        set_up = {ids, limit, value}

        if ids in allowed do
          assert {^set_up, {:ok, _result}} = {set_up, result}
          # Between two tenants the lines are still those of the order's own.
          left = if ids == "acme", do: [2, 3, 4], else: [3, 4]
          assert {set_up, line_ids(db)} == {set_up, left}
        else
          assert {^set_up, {:error, %{code: :unbound_child_tenant} = error}} = {set_up, result}
          assert error.message =~ "declare tenant_id as the tenant of the root too"
          assert {set_up, line_ids(db)} == {set_up, [1, 2, 3, 4]}
        end
      end
    end

    test "a required filter of the root's domain is refused alike", %{db: db} do
      for root <- [:site_id, nil], value <- ["acme", {:!=, "beta"}] do
        domain = :tenant_id |> declared(:tenant_id) |> put_in([:source, :tenant_field], root)
        engine = domain |> Map.put(:required_filters, [{"tenant_id", value}]) |> configure(db)

        for lines <- [[], %{"mode" => "delta", "delete" => [%{"id" => 3}]}] do
          reset_lines(db)
          assert {:error, %{code: :unbound_child_tenant}} = update(engine, %{"lines" => lines})
          assert line_ids(db) == [1, 2, 3, 4]
        end

        # One that only describes the order refuses nothing.
        engine = domain |> Map.put(:required_filters, [{"note", {:!=, "x"}}]) |> configure(db)
        reset_lines(db)
        assert {:ok, _result} = update(engine, %{"lines" => []})
        # An order that declares its tenant keeps the other tenant's lines.
        assert line_ids(db) == if(root, do: [3, 4], else: [])
      end
    end

    test "a wider limit beside it keeps the narrower one or is refused", %{db: db} do
      either = {:or, [{"tenant_id", "acme"}, {"note", "old"}]}

      for root <- [:site_id, nil],
          host <- [:host_filter, :mark_host_scope],
          {wider, settles} <- [
            {{"tenant_id", {:in, ["acme", "beta"]}}, true},
            {{"tenant_id", {:!=, "zz"}}, false},
            {either, false}
          ],
          by <- [:with_tenant, :require_tenant_filter, :option, :context] do
        domain = :tenant_id |> declared(:tenant_id) |> put_in([:source, :tenant_field], root)
        engine = domain |> configure(db) |> limit(host, {"tenant_id", "acme"})

        {engine, opts} =
          case by do
            :with_tenant -> {Selecto.with_tenant(engine, %{required_filters: [wider]}), []}
            :require_tenant_filter -> {Selecto.Tenant.require_tenant_filter(engine, wider), []}
            :option -> {engine, [required_filters: [wider]]}
            :context -> {engine, [context: %{required_filters: [wider]}]}
          end

        reset_lines(db)
        result = update(engine, %{"lines" => []}, opts)
        set_up = {root, host, wider, by}

        # The option and the context take no list, and the filters of a root
        # without a tenant do not reach the lines.
        if settles and (by == :with_tenant or {by, root} == {:require_tenant_filter, :site_id}) do
          assert {^set_up, {:ok, _result}} = {set_up, result}
          assert {set_up, line_ids(db)} == {set_up, [3, 4]}
        else
          assert {^set_up, {:error, _error}} = {set_up, result}
          assert {set_up, line_ids(db)} == {set_up, [1, 2, 3, 4]}
        end
      end
    end
  end

  defp id(write, id), do: SelectoUpdato.filter(write, {"id", id})

  defp line_domain, do: tenant_domain().writes.relationships.lines.domain

  defp new_line(id, site),
    do: %{"id" => id, "parent_id" => 1, "tenant_id" => "acme", "site_id" => site}

  defp limited(limit, domain, db) do
    filters = [{"site_id", "S1"}]
    engine = &(&1 |> configure(db) |> Selecto.with_tenant("acme"))

    case limit do
      :with_tenant ->
        context = %{tenant_id: "acme", required_filters: filters}
        {domain |> configure(db) |> Selecto.with_tenant(context), []}

      :context ->
        {engine.(domain), [context: %{required_filters: filters}]}

      :option ->
        {engine.(domain), [required_filters: filters]}

      :domain ->
        {engine.(Map.put(domain, :required_filters, filters)), []}

      :require_tenant_filter ->
        {domain |> engine.() |> Selecto.Tenant.require_tenant_filter(hd(filters)), []}
    end
  end

  # The lines that a write naming one of them changes or deletes.
  defp reached(db, engine, change) do
    for id <- 1..4,
        reset_lines(db),
        lines = %{"mode" => "delta", change => [%{"id" => id, "note" => "new"} |> line(change)]},
        match?({:ok, _result}, engine |> update(%{"lines" => lines})),
        do: id
  end

  defp line(attrs, "delete"), do: Map.delete(attrs, "note")
  defp line(attrs, _change), do: attrs

  # Tenant and site of the four lines.
  defp reset_lines(db) do
    sql(db, "DELETE FROM lines")

    for {{tenant, site}, id} <-
          Enum.with_index(
            [{"acme", "acme"}, {"acme", "beta"}, {"beta", "beta"}, {"beta", "acme"}],
            1
          ) do
      sql(
        db,
        "INSERT INTO lines (id, parent_id, tenant_id, site_id, note) " <>
          "VALUES (#{id}, 1, '#{tenant}', '#{site}', 'old')"
      )
    end
  end

  defp line_ids(db), do: List.flatten(sql(db, "SELECT id FROM lines ORDER BY id"))

  # Their write scopes left out, which need a bound tenant.
  defp declared(root, lines) do
    path = [:writes, :relationships, :lines, :domain]
    domain = unscoped(tenant_domain(), :host_filter)
    domain = put_in(domain, [:source, :tenant_field], root)

    if lines,
      do: put_in(domain, path ++ [:source, :tenant_field], lines),
      else: update_in(domain, path ++ [:source], &Map.delete(&1, :tenant_field))
  end

  # A host that binds no tenant can limit it with a filter.
  defp tenant_limits(site),
    do: [
      with_tenant: "acme",
      with_tenant: site,
      host_filter: "acme",
      require_tenant_filter: "acme"
    ]

  defp limit(engine, :with_tenant, tenant), do: Selecto.with_tenant(engine, tenant)

  defp limit(engine, :mark_host_scope, filter),
    do: engine |> Selecto.filter(filter) |> Selecto.Tenant.mark_host_scope()

  defp limit(engine, function, {_field, _value} = filter),
    do: apply(Selecto.Tenant, function, [engine, filter])

  defp limit(engine, function, tenant), do: limit(engine, function, {"tenant_id", tenant})

  # A write scope needs a bound tenant.
  defp unscoped(domain, :with_tenant), do: domain

  defp unscoped(domain, limit) do
    domain
    |> update_in([:writes], &Map.delete(&1, :scope))
    |> update_in([:writes, :relationships], fn relationships ->
      Map.new(relationships, fn {name, spec} ->
        {name, Map.update!(spec, :domain, &unscoped(&1, limit))}
      end)
    end)
  end

  defp outcome({:ok, _result}), do: :ok
  defp outcome({:error, %{message: "Final collection violates" <> _}}), do: :violation
  defp outcome({:error, %{code: :data_rule_failed}}), do: :violation
  defp outcome({:error, error}), do: error

  defp reset_sites(db) do
    sql(db, "DELETE FROM lines")

    sql(
      db,
      "INSERT INTO lines VALUES (1, 1, 'acme', 'S1', 'old'), (2, 1, 'acme', 'S2', 'old'), " <>
        "(3, 1, 'beta', 'S2', 'old'), (4, 1, 'beta', 'S1', 'old')"
    )
  end

  defp assert_others_kept(db) do
    assert sql(db, "SELECT * FROM lines WHERE id IN (2, 3, 4)") == [
             [2, 1, "acme", "S2", "old"],
             [3, 1, "beta", "S2", "old"],
             [4, 1, "beta", "S1", "old"]
           ]
  end

  # The named tables write under the site, the others under the tenant.
  defp two_column_domain(scoped) do
    domain = tenant_domain()
    scope = [:writes, :scope, :tenant, :field]
    path = [:writes, :relationships, :lines, :domain]
    domain = if "lines" in scoped, do: put_in(domain, path ++ scope, :site_id), else: domain
    if "orders" in scoped, do: put_in(domain, scope, :site_id), else: domain
  end

  defp without_site(domain) do
    domain
    |> update_in([:source, :columns], &Map.delete(&1, :site_id))
    |> update_in([:source, :fields], &List.delete(&1, :site_id))
    |> update_in([:writes, :fields], &Map.delete(&1, :site_id))
  end

  defp update(engine, changes, opts \\ []) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.update(Map.put(changes, "note", "seen"))
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute(engine, opts)
  end

  defp engine(db, domain), do: domain |> configure(db) |> Selecto.with_tenant("acme")

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp deleted(db), do: [1, 2] -- List.flatten(sql(db, "SELECT id FROM lines"))

  defp rows(db, table, tenant),
    do: sql(db, "SELECT id, note FROM #{table} WHERE tenant_id = '#{tenant}' COLLATE BINARY")

  defp reset(db, table, rows) do
    sql(db, "DELETE FROM #{table}")

    for {id, tenant} <- rows do
      sql(
        db,
        "INSERT INTO #{table} (id, parent_id, tenant_id, note) VALUES (#{id}, 1, '#{tenant}', 'old')"
      )
    end
  end

  defp tenant_domain do
    parts = domain("parts", %{})
    lines = domain("lines", %{parts: relationship(parts)})
    domain("orders", %{lines: relationship(lines)})
  end

  # Reads and writes are limited by tenant_id and, in writes, by the site too.
  defp site_domain do
    tenant_domain()
    |> put_in([:writes, :scope, :tenant, :field], :site_id)
    |> Map.put(:required_filters, [{"site_id", "acme"}])
  end

  defp child_tenant(domain, field) do
    path = [:writes, :relationships, :lines, :domain]

    domain
    |> put_in(path ++ [:source, :tenant_field], field)
    |> put_in(path ++ [:writes, :scope, :tenant, :field], field)
  end

  defp relationship(domain) do
    %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete, :upsert],
      domain: domain,
      child_key: :parent_id,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: true,
      write: %{modes: [:full_set, :delta], create: true, update: true, delete: true}
    }
  end

  defp domain(table, relationships) do
    columns = %{
      id: %{type: :integer},
      parent_id: %{type: :integer},
      tenant_id: %{type: :string},
      site_id: %{type: :string},
      note: %{type: :string}
    }

    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true}
        },
        fields:
          Map.new(columns, fn {name, _} ->
            {name, %{insertable: true, updatable: name == :note}}
          end),
        scope: %{tenant: %{required: true, field: :tenant_id}},
        relationships: relationships
      }
    }
  end

  defp open(collation) do
    {:ok, db} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Adapter.disconnect(db) end)

    for {table, parent} <- [{"orders", "orders"}, {"lines", "orders"}, {"parts", "lines"}] do
      sql(
        db,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, " <>
          "parent_id INTEGER REFERENCES #{parent} (id), " <>
          "tenant_id TEXT COLLATE #{collation}, site_id TEXT COLLATE #{collation}, note TEXT)"
      )
    end

    sql(db, "INSERT INTO orders VALUES (1, NULL, 'acme', 'acme', 'root')")
    db
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end
end
