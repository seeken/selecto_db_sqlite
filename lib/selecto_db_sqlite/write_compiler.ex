defmodule SelectoDBSQLite.WriteCompiler do
  @moduledoc false

  alias Selecto.Builder.TimeText, as: TimeKinds
  alias Selecto.SQL.TypedParam

  alias Selecto.Write.{
    AssociationRows,
    Batch,
    Command,
    Error,
    Members,
    Preview,
    ReferenceConditions,
    ReferenceGuards
  }

  alias SelectoDBSQLite.{TimeText, TypedValue}

  @spec preview(Command.t() | Batch.t(), keyword()) ::
          {:ok, Preview.t()} | {:error, Error.t()}
  def preview(%Batch{commands: commands}, opts) do
    with {:ok, statements} <- map_commands(commands, &compile(&1, opts)) do
      {:ok, %Preview{statements: statements, metadata: %{dialect: :sqlite, atomic?: true}}}
    end
  end

  def preview(%Command{} = command, opts) do
    with {:ok, statement} <- compile(command, opts) do
      {:ok, %Preview{statements: [statement], metadata: %{dialect: :sqlite}}}
    end
  end

  @spec compile(Command.t(), keyword()) ::
          {:ok, %{text: String.t(), params: [term()]}} | {:error, Error.t()}
  def compile(%Command{operation: :insert} = command, opts), do: compile_insert(command, opts)
  def compile(%Command{operation: :upsert} = command, opts), do: compile_upsert(command, opts)
  def compile(%Command{operation: :update} = command, opts), do: compile_update(command, opts)
  def compile(%Command{operation: :delete} = command, opts), do: compile_delete(command, opts)

  @doc false
  # The statement that holds a generated key to its guards (ReferenceGuards.for_key/3).
  def compile_key_check(%Command{} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments) do
      {:ok,
       %{
         text: "SELECT CASE WHEN #{guards.text} THEN 1 ELSE 0 END",
         params: guards.params
       }}
    end
  end

  @doc false
  # Whether an update finds a row, for one whose guards let it write none.
  def compile_match(%Command{} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, predicate} <- compile_predicate(command.predicate, opts, 0) do
      {:ok,
       %{
         text:
           "SELECT EXISTS (SELECT 1 FROM #{quote_relation(command.relation)} WHERE #{predicate.text})",
         params: predicate.params
       }}
    end
  end

  defp compile_insert(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :insert),
         {:ok, returning} <- compile_returning(command.returning),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments) do
      {columns, values, params} = assignment_parts(assignments)

      values_clause =
        if guards.text,
          do: "SELECT #{Enum.join(values, ", ")} WHERE #{guards.text}",
          else: "VALUES (#{Enum.join(values, ", ")})"

      {:ok,
       %{
         text:
           "INSERT INTO #{quote_relation(command.relation)} (#{Enum.join(columns, ", ")}) " <>
             values_clause <> returning,
         params: params ++ guards.params
       }}
    end
  end

  defp compile_upsert(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :upsert),
         {:ok, conflict_target} <- compile_conflict_target(command.metadata),
         {:ok, update_assignments} <-
           compile_upsert_update_fields(command.metadata, assignments),
         {:ok, returning} <- compile_returning(command.returning),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments) do
      {columns, values, params} = assignment_parts(assignments)

      values_clause =
        if guards.text,
          do: "SELECT #{Enum.join(values, ", ")} WHERE #{guards.text}",
          else: "VALUES (#{Enum.join(values, ", ")})"

      {scope, scope_params} = conflict_scope(update_assignments, command, opts)

      {:ok,
       %{
         text:
           "INSERT INTO #{quote_relation(command.relation)} (#{Enum.join(columns, ", ")}) " <>
             values_clause <>
             " ON CONFLICT (#{conflict_target}) #{compile_conflict_action(update_assignments)}" <>
             scope <> returning,
         params: params ++ guards.params ++ scope_params
       }}
    end
  end

  defp compile_update(%Command{predicate: nil}, _opts),
    do: {:error, Error.new(:missing_predicate, "update requires a portable predicate")}

  defp compile_update(%Command{metadata: %{reference_only: true}} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with true <-
           command.assignments == [] or
             {:error,
              Error.new(:invalid_command, "reference-only anchor cannot include assignments")},
         {:ok, projection} <- compile_anchor_projection(command.returning),
         {:ok, predicate} <- compile_predicate(command.predicate, opts, 0) do
      {:ok,
       %{
         text:
           "SELECT #{projection} FROM #{quote_relation(command.relation)} WHERE #{predicate.text}",
         params: predicate.params
       }}
    end
  end

  defp compile_update(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :update),
         {:ok, predicate} <-
           compile_predicate(command.predicate, opts, assignment_parameter_count(assignments)),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments),
         {:ok, returning} <- compile_returning(command.returning) do
      {columns, values, assignment_params} = assignment_parts(assignments)
      set = Enum.zip_with(columns, values, &"#{&1} = #{&2}") |> Enum.join(", ")

      guard_text =
        case guards.text do
          nil -> ""
          text -> " AND " <> renumber(text, length(predicate.params))
        end

      {:ok,
       %{
         text:
           "UPDATE #{quote_relation(command.relation)} SET #{set} WHERE #{predicate.text}" <>
             guard_text <> returning,
         params: assignment_params ++ predicate.params ++ guards.params
       }}
    end
  end

  defp compile_delete(%Command{predicate: nil}, _opts),
    do: {:error, Error.new(:missing_predicate, "delete requires a portable predicate")}

  defp compile_delete(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, predicate} <- compile_predicate(command.predicate, opts, 0),
         {:ok, returning} <- compile_returning(command.returning) do
      {:ok,
       %{
         text:
           "DELETE FROM #{quote_relation(command.relation)} WHERE #{predicate.text}" <> returning,
         params: predicate.params
       }}
    end
  end

  @doc false
  # The caller's own conditions (`metadata.caller_predicates`) keep the column's
  # collation, as in a read, beside the host's on the same column.
  def compile_predicate(predicate, opts \\ [], offset \\ 0) do
    opts =
      if predicate in Keyword.get(opts, :caller_predicates, []),
        do: Keyword.put(opts, :exact_fields, []),
        else: opts

    compile_condition(predicate, opts, offset)
  end

  defp compile_condition({:and, predicates}, opts, offset) when is_list(predicates),
    do: compile_predicate_list(predicates, " AND ", opts, offset)

  defp compile_condition({:or, predicates}, opts, offset) when is_list(predicates),
    do: compile_predicate_list(predicates, " OR ", group_opts(opts), offset)

  defp compile_condition({:not, predicate}, opts, offset) do
    opts = opts |> group_opts() |> Keyword.put(:negated, true)

    with {:ok, compiled} <- compile_predicate(predicate, opts, offset) do
      {:ok, %{text: "NOT (#{compiled.text})", params: compiled.params}}
    end
  end

  defp compile_condition({:in, {:field, field}, values}, opts, offset)
       when is_list(values) and values != [] do
    case time_condition(field, "IN", values, opts) do
      nil -> compile_membership(field, values, opts, offset)
      compiled -> compiled
    end
  end

  defp compile_condition({operator, {:field, field}, value}, opts, offset)
       when operator in [:eq, :neq, :gt, :gte, :lt, :lte] do
    operator_text = %{eq: "=", neq: "!=", gt: ">", gte: ">=", lt: "<", lte: "<="}[operator]

    case time_condition(field, operator_text, [value], opts) do
      nil -> compile_comparison({operator, operator_text}, field, value, opts, offset)
      compiled -> compiled
    end
  end

  defp compile_condition({:member, {:field, field}, members}, opts, offset),
    do:
      {:ok, Members.condition(members, quote_field(field, opts), SelectoDBSQLite.Adapter, offset)}

  defp compile_condition({:associated, association}, opts, offset) do
    AssociationRows.condition(
      association,
      SelectoDBSQLite.Adapter,
      opts[:predicate_relation_alias],
      offset,
      &compile_condition(&1, opts, &2)
    )
  end

  defp compile_condition({:is_null, {:field, field}}, opts, _offset),
    do: {:ok, %{text: "#{quote_field(field, opts)} IS NULL", params: []}}

  defp compile_condition({:not_null, {:field, field}}, opts, _offset),
    do: {:ok, %{text: "#{quote_field(field, opts)} IS NOT NULL", params: []}}

  defp compile_condition(predicate, _opts, _offset) do
    {:error,
     Error.new(:invalid_predicate, "unsupported portable SQLite predicate",
       details: %{predicate: predicate}
     )}
  end

  # Timestamps compare by time, as in a read; nil for any other comparison.
  defp time_condition(field, operator, values, opts) do
    type = field_type(field, opts)
    column = quote_field(field, opts)
    guard? = not Keyword.get(opts, :negated, false)

    cond do
      is_nil(TimeKinds.type_kind(type)) ->
        nil

      operator != "IN" and time_operand(hd(values), opts) != nil ->
        {kind, operand} = time_operand(hd(values), opts)
        keys = [TimeText.key(TimeKinds.type_kind(type), column), TimeText.key(kind, operand)]
        {:ok, %{text: keys |> Enum.intersperse(" #{operator} ") |> to_string(), params: []}}

      true ->
        with {:ok, bound} <- time_values(values, opts),
             {:ok, {text, params}} <-
               TimeText.write_compare(type, column, operator, bound, guard?) do
          {:ok, %{text: text, params: params}}
        else
          :error ->
            {:error,
             Error.new(:invalid_value, "the value is not one of the column's type",
               details: %{field: to_string(field), type: type}
             )}

          _other ->
            nil
        end
    end
  end

  # The time that SQL gives: the current one, or another column's.
  defp time_operand({:literal, {:system, clock}} = now, opts) when clock in [:now, :utc_now] do
    {:ok, %{text: text}} = compile_value(now, opts)
    {:instant, text}
  end

  defp time_operand({:field, field}, opts) do
    if kind = TimeKinds.type_kind(field_type(field, opts)), do: {kind, quote_field(field, opts)}
  end

  defp time_operand(_value, _opts), do: nil

  defp time_values(values, opts) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, bound} ->
      case value do
        {:literal, value} ->
          {:cont, {:ok, bound ++ [value]}}

        {:context, key} ->
          case fetch_context(Keyword.get(opts, :context, %{}), key) do
            {:ok, value} -> {:cont, {:ok, bound ++ [value]}}
            :error -> {:halt, nil}
          end

        value when is_tuple(value) ->
          {:halt, nil}

        value ->
          {:cont, {:ok, bound ++ [value]}}
      end
    end)
  end

  defp field_type(field, opts),
    do: opts |> Keyword.get(:mutation_field_types, %{}) |> Map.get(to_string(field))

  defp compile_membership(field, values, opts, offset) do
    values
    |> Enum.reduce_while({:ok, [], offset}, fn value, {:ok, compiled, next} ->
      case compile_value(value, opts, next) do
        {:ok, item} -> {:cont, {:ok, [item | compiled], next + length(item.params)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, compiled, _next} ->
        column = quote_field(field, opts)
        compiled = Enum.reverse(compiled)

        if exact_field?(field, opts) do
          equalities = Enum.map(compiled, &exact_equality(column, &1))

          {:ok,
           %{
             text: "(" <> Enum.map_join(equalities, " OR ", & &1.text) <> ")",
             params: Enum.flat_map(equalities, & &1.params)
           }}
        else
          {:ok,
           %{
             text: "#{column} IN (#{Enum.map_join(compiled, ", ", & &1.text)})",
             params: Enum.flat_map(compiled, & &1.params)
           }}
        end

      error ->
        error
    end
  end

  defp compile_comparison({operator, operator_text}, field, value, opts, offset) do
    with {:ok, compiled} <- compile_value(value, opts, offset) do
      column = quote_field(field, opts)

      if operator in [:eq, :neq] and
           (exact_field?(field, opts) or exact_value_field?(value, opts)) do
        exact = exact_equality(column, compiled)
        {:ok, if(operator == :eq, do: exact, else: %{exact | text: "NOT " <> exact.text})}
      else
        {:ok, %{text: "#{column} #{operator_text} #{compiled.text}", params: compiled.params}}
      end
    end
  end

  @doc false
  def compile_value(value, opts \\ [], offset \\ 0)

  def compile_value({:mutation, ast}, opts, offset),
    do: SelectoDBSQLite.Mutation.compile(ast, opts, offset)

  # In the form that a bound datetime has, since SQLite compares them as text.
  def compile_value({:literal, {:system, clock}}, _opts, _offset)
      when clock in [:now, :utc_now],
      do: {:ok, %{text: "strftime('%Y-%m-%dT%H:%M:%S', 'now')", params: []}}

  def compile_value({:literal, value}, _opts, offset), do: parameter(value, offset)

  def compile_value({:context, key}, opts, offset) do
    case fetch_context(Keyword.get(opts, :context, %{}), key) do
      {:ok, value} ->
        parameter(value, offset)

      :error ->
        {:error,
         Error.new(:missing_context, "required write context value is missing",
           details: %{key: key}
         )}
    end
  end

  def compile_value({:field, field}, opts, _offset),
    do: {:ok, %{text: quote_field(field, opts), params: []}}

  def compile_value({kind, _}, _opts, _offset) when kind in [:unsafe_sql, :unsafe_fragment],
    do: {:error, Error.new(:invalid_command, "raw SQL is not allowed in portable writes")}

  def compile_value(value, _opts, offset), do: parameter(value, offset)

  defp compile_assignments(assignments, opts) do
    assignments
    |> Enum.reduce_while({:ok, [], 0}, fn %{field: field, value: value},
                                          {:ok, compiled, offset} ->
      with {:ok, value} <- stored_literal(field, value, opts),
           {:ok, compiled_value} <- compile_value(value, opts, offset) do
        assignment = %{
          field: field,
          column: quote_identifier(field),
          text: cast_assignment(compiled_value.text, field, opts),
          params: compiled_value.params,
          literal?: match?({:literal, _}, value)
        }

        {:cont, {:ok, [assignment | compiled], offset + length(compiled_value.params)}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, assignments, _offset} -> {:ok, Enum.reverse(assignments)}
      error -> error
    end
  end

  defp stored_literal(_field, {:literal, {:system, _clock}} = value, _opts), do: {:ok, value}

  # A preview shows where the value of another row of the graph will be.
  defp stored_literal(_field, {:literal, {:generated, _node, _row, _key}} = value, _opts),
    do: {:ok, value}

  defp stored_literal(field, {:literal, value}, opts) when not is_struct(value, TypedParam) do
    type = opts |> Keyword.get(:mutation_field_types, %{}) |> Map.get(to_string(field))

    with :ok <- TypedValue.validate(field, type, value),
         {:ok, value} <- TypedValue.stored(field, type, value),
         do: {:ok, {:literal, value}}
  end

  defp stored_literal(_field, value, _opts), do: {:ok, value}

  # A guard proves the referenced row exists. A guard that names
  # `tenant_field` must also carry `tenant_value`; the referenced row must then
  # belong to that tenant. Its columns are qualified by a subquery alias so a
  # column missing from the referenced relation fails instead of resolving to
  # the outer write target. Only a literal is what the row will store: an
  # expression also binds one parameter, and the guard would check that instead.
  defp compile_foreign_key_guards(metadata, assignments) do
    metadata
    |> ReferenceGuards.before()
    |> Enum.reduce_while({:ok, [], [], assignment_parameter_count(assignments)}, fn guard,
                                                                                    {:ok, texts,
                                                                                     params,
                                                                                     offset} ->
      with %{field: field, relation: relation, target_field: target_field} <- guard,
           %{literal?: true, params: [value]} <-
             Enum.find(assignments, &(to_string(&1.field) == to_string(field))),
           true <- valid_ref?(relation) and valid_ref?(target_field),
           {:ok, tenant} <- foreign_key_guard_tenant(guard),
           {:ok, presence} <- guard_presence(guard, tenant) do
        {text, guard_params} =
          foreign_key_guard_text(presence, relation, target_field, value, tenant)

        {:cont, {:ok, [text | texts], params ++ guard_params, offset + length(guard_params)}}
      else
        _ ->
          {:halt,
           {:error,
            Error.new(
              :invalid_foreign_key_guard,
              "foreign-key guard must reference an assigned scalar value",
              details: %{guard: guard}
            )}}
      end
    end)
    |> case do
      {:ok, [], [], _offset} ->
        {:ok, %{text: nil, params: []}}

      {:ok, texts, params, _offset} ->
        {:ok, %{text: texts |> Enum.reverse() |> Enum.join(" AND "), params: params}}

      error ->
        error
    end
  end

  defp foreign_key_guard_tenant(guard) do
    case {Map.fetch(guard, :tenant_field), Map.get(guard, :tenant_value)} do
      {:error, _value} ->
        {:ok, nil}

      {{:ok, tenant_field}, tenant_value} when not is_nil(tenant_value) ->
        exact? = Map.get(guard, :tenant_exact, true) != false

        if valid_ref?(tenant_field),
          do: {:ok, {tenant_field, tenant_value, exact?}},
          else: :error

      _invalid ->
        :error
    end
  end

  defp foreign_key_guard_text(:required, relation, target_field, value, nil) do
    {"EXISTS (SELECT 1 FROM #{quote_relation(relation)} WHERE " <>
       "#{quote_identifier(target_field)} = ?)", [value]}
  end

  # The parent's tenant column compares by its stored bytes unless the domain
  # types it as a value that compares exactly already (`tenant_exact: false`),
  # so a tenant 't1' guard never admits a parent of 'T1' or 't1 '.
  defp foreign_key_guard_text(
         presence,
         relation,
         target_field,
         value,
         {tenant_field, tenant, exact?}
       ) do
    alias_name = quote_identifier("selecto_fk_parent")
    column = "#{alias_name}.#{quote_identifier(tenant_field)}"

    {scope, params} = guard_tenant(%{tenant_value: tenant, tenant_exact: exact?}, column, 0)

    {guard_exists(
       presence,
       "SELECT 1 FROM #{quote_relation(relation)} AS #{alias_name}",
       "#{alias_name}.#{quote_identifier(target_field)} = ?",
       scope
     ), [value | params]}
  end

  @doc false
  # The tenant column of a referenced row, held to the tenants of a guard.
  def guard_tenant(%{tenant_value: tenant} = guard, column, _offset) do
    exact? = Map.get(guard, :tenant_exact, true) != false

    scopes =
      for tenant <- List.wrap(tenant), bound = %{text: "?", params: [tenant]} do
        if exact?,
          do: exact_equality(column, bound),
          else: %{bound | text: "#{column} = ?"}
      end

    {scopes |> Enum.map(& &1.text) |> any_of(), Enum.flat_map(scopes, & &1.params)}
  end

  defp guard_presence(guard, tenant) do
    case Map.get(guard, :presence, :required) do
      :required -> {:ok, :required}
      :optional when not is_nil(tenant) -> {:ok, :optional}
      _invalid -> :error
    end
  end

  # A guard with `presence: :optional` takes a missing row, but none of the key
  # that is not the tenant's.
  defp guard_exists(:required, from, key, scope), do: "EXISTS (#{from} WHERE #{key} AND #{scope})"

  defp guard_exists(:optional, from, key, scope),
    do: "NOT EXISTS (#{from} WHERE #{key} AND NOT COALESCE(#{scope}, FALSE))"

  defp any_of([text]), do: text
  defp any_of(texts), do: "(#{Enum.join(texts, " OR ")})"

  # The caller's conditions stand beside the host's. An equal one inside :or or
  # :not is a part of a condition of the host.
  defp group_opts(opts), do: Keyword.delete(opts, :caller_predicates)

  defp compile_predicate_list([], _separator, _opts, _offset),
    do: {:error, Error.new(:invalid_predicate, "boolean predicate groups must not be empty")}

  defp compile_predicate_list(predicates, separator, opts, offset) do
    predicates
    |> Enum.reduce_while({:ok, [], [], offset}, fn predicate, {:ok, texts, params, next} ->
      case compile_predicate(predicate, opts, next) do
        {:ok, compiled} ->
          {:cont,
           {:ok, [compiled.text | texts], params ++ compiled.params,
            next + length(compiled.params)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, texts, params, _next} ->
        {:ok,
         %{text: "(" <> (texts |> Enum.reverse() |> Enum.join(separator)) <> ")", params: params}}

      error ->
        error
    end
  end

  defp compile_anchor_projection(:all), do: {:ok, "*"}

  defp compile_anchor_projection(fields) when is_list(fields) and fields != [],
    do: {:ok, Enum.map_join(fields, ", ", &quote_identifier/1)}

  defp compile_anchor_projection(_returning) do
    {:error, Error.new(:invalid_command, "reference-only anchor requires returning fields")}
  end

  defp compile_returning(:none), do: {:ok, ""}
  defp compile_returning(:all), do: {:ok, " RETURNING *"}

  defp compile_returning(fields) when is_list(fields),
    do: {:ok, " RETURNING " <> Enum.map_join(fields, ", ", &quote_identifier/1)}

  defp compile_returning(value),
    do:
      {:error,
       Error.new(:invalid_command, "invalid returning specification",
         details: %{returning: value}
       )}

  defp compile_conflict_target(metadata) do
    case Map.get(metadata, :conflict_target) do
      fields when is_list(fields) and fields != [] ->
        if Enum.all?(fields, &valid_ref?/1),
          do: {:ok, Enum.map_join(fields, ", ", &quote_identifier/1)},
          else: {:error, Error.new(:invalid_command, "upsert conflict target is invalid")}

      _ ->
        {:error, Error.new(:invalid_command, "upsert requires a non-empty conflict target")}
    end
  end

  defp compile_upsert_update_fields(metadata, assignments) do
    case Map.fetch(metadata, :upsert_update_fields) do
      {:ok, fields} when is_list(fields) ->
        normalized = Enum.map(fields, &to_string/1)
        assigned = MapSet.new(assignments, &to_string(&1.field))

        cond do
          not Enum.all?(fields, &valid_ref?/1) ->
            invalid_upsert_fields(fields, :invalid_field)

          length(normalized) != MapSet.size(MapSet.new(normalized)) ->
            invalid_upsert_fields(fields, :duplicate_field)

          Enum.any?(normalized, &(not MapSet.member?(assigned, &1))) ->
            invalid_upsert_fields(fields, :field_not_assigned)

          true ->
            requested = MapSet.new(normalized)
            {:ok, Enum.filter(assignments, &MapSet.member?(requested, to_string(&1.field)))}
        end

      _ ->
        {:error,
         Error.new(:invalid_command, "upsert requires a domain-governed update field list")}
    end
  end

  defp invalid_upsert_fields(fields, reason),
    do:
      {:error,
       Error.new(:invalid_command, "invalid domain-governed upsert update field list",
         details: %{fields: fields, reason: reason}
       )}

  defp compile_conflict_action([]), do: "DO NOTHING"

  defp compile_conflict_action(assignments) do
    set = Enum.map_join(assignments, ", ", &"#{&1.column} = EXCLUDED.#{&1.column}")
    "DO UPDATE SET " <> set
  end

  # A unique index on a COLLATE NOCASE or RTRIM tenant column makes 'T1'
  # conflict with the row of 't1'. The update then belongs to another tenant,
  # so it applies only when the stored tenant is exactly the submitted one;
  # otherwise no row is affected.
  #
  # It also applies only to a row that meets the conditions of its reference.
  defp conflict_scope([], _command, _opts), do: {"", []}

  defp conflict_scope(_update_assignments, command, opts) do
    exact =
      command.metadata
      |> Map.get(:conflict_target, [])
      |> Enum.filter(&exact_field?(&1, opts))
      |> Enum.map(fn field ->
        column = quote_identifier(field)
        # An unqualified column of DO UPDATE is the stored row's.
        exact_bytes(column) <> " = " <> exact_bytes("EXCLUDED." <> column)
      end)

    exact = exact ++ stored_tenants(command, opts)

    {conditions, params} =
      case ReferenceConditions.conflict(command, SelectoDBSQLite.Adapter, &guard_tenant/3, 0) do
        nil -> {exact, []}
        {text, params} -> {exact ++ [text], params}
      end

    if conditions == [],
      do: {"", []},
      else: {" WHERE " <> Enum.join(conditions, " AND "), params}
  end

  # The row that an upsert finds keeps its tenant.
  defp stored_tenants(command, opts) do
    for field <- Map.get(command.metadata, :stored_tenants, []) do
      column = quote_identifier(field)
      value = "EXCLUDED." <> column

      cond do
        ReferenceConditions.no_tenant?(command, field) -> column <> " IS NULL"
        exact_field?(field, opts) -> exact_bytes(column) <> " = " <> exact_bytes(value)
        true -> column <> " = " <> value
      end
    end
  end

  defp require_assignments([], operation),
    do: {:error, Error.new(:invalid_command, "#{operation} requires at least one assignment")}

  defp require_assignments(_assignments, _operation), do: :ok

  defp assignment_parts(assignments),
    do:
      {Enum.map(assignments, & &1.column), Enum.map(assignments, & &1.text),
       Enum.flat_map(assignments, & &1.params)}

  defp assignment_parameter_count(assignments),
    do: assignments |> Enum.flat_map(& &1.params) |> length()

  defp with_field_types(opts, metadata) do
    types =
      Map.get(metadata, :field_types, %{})
      |> Map.new(fn {field, type} -> {to_string(field), type} end)

    # Tenant and site columns (`metadata.tenant_fields`) compare exactly unless
    # the domain types them as a value that already does (integer, decimal).
    exact =
      metadata
      |> Map.get(:tenant_fields, [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.filter(&(Selecto.Builder.ExactCompare.type_mode(Map.get(types, &1)) != false))

    opts
    |> Keyword.put(:mutation_field_types, types)
    |> Keyword.put(:exact_fields, exact)
    |> Keyword.put(:caller_predicates, Map.get(metadata, :caller_predicates, []))
  end

  @doc false
  # The predicate options of a compiled command, or of a request for its stored
  # row, for what evaluates its predicate outside the statement.
  def predicate_opts(%{metadata: metadata}, opts), do: with_field_types(opts, metadata)

  defp exact_field?(field, opts), do: to_string(field) in Keyword.get(opts, :exact_fields, [])

  defp exact_value_field?({:field, field}, opts), do: exact_field?(field, opts)
  defp exact_value_field?(_value, _opts), do: false

  # `column = value` decided on the stored value, whatever the column's
  # COLLATE clause (the read side's form is Selecto.Builder.ExactCompare's
  # `:sqlite` mode). The native comparison stays first for the index.
  defp exact_equality(column, value) do
    {text, params} = exact_operand(column, value)

    %{
      text: "(#{column} = #{value.text} AND #{exact_bytes(column)} = #{text})",
      params: value.params ++ params
    }
  end

  defp exact_operand(_column, %{text: "?", params: [value]}) when is_binary(value),
    do: {"CAST(? AS BLOB)", [value]}

  # An integer compares as a number with a number and by its digits with text.
  defp exact_operand(column, %{text: "?", params: [value]}) when is_integer(value),
    do:
      {"CASE WHEN typeof(#{column}) = 'text' THEN CAST(CAST(? AS TEXT) AS BLOB) ELSE ? END",
       [value, value]}

  defp exact_operand(_column, %{text: "?", params: params}), do: {"?", params}

  defp exact_operand(_column, %{text: text, params: params}),
    do: {exact_bytes(text), params ++ params ++ params}

  # Text as its bytes and everything else as it is. CASE has no affinity, so
  # numeric keys stay numeric.
  defp exact_bytes(expression),
    do:
      "CASE WHEN typeof(#{expression}) = 'text' THEN CAST(#{expression} AS BLOB) " <>
        "ELSE #{expression} END"

  defp cast_assignment(text, _field, _opts), do: text

  defp parameter(%TypedParam{value: value} = typed, offset) do
    with {:ok, compiled} <- parameter(value, offset) do
      {:ok, %{compiled | text: typed |> TypedParam.sql(compiled.text) |> IO.iodata_to_binary()}}
    end
  end

  defp parameter(value, _offset), do: {:ok, %{text: "?", params: [value]}}

  defp renumber(text, _delta), do: text

  defp map_commands(commands, fun) do
    Enum.reduce_while(commands, {:ok, []}, fn command, {:ok, statements} ->
      case fun.(command) do
        {:ok, statement} -> {:cont, {:ok, statements ++ [statement]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp quote_relation(relation),
    do: relation |> to_string() |> String.split(".") |> Enum.map_join(".", &quote_identifier/1)

  defp quote_identifier(identifier),
    do: identifier |> to_string() |> String.replace("\"", "\"\"") |> then(&"\"#{&1}\"")

  defp quote_field(field, opts) do
    case Keyword.get(opts, :predicate_relation_alias) do
      nil -> quote_identifier(field)
      alias_name -> quote_identifier(alias_name) <> "." <> quote_identifier(field)
    end
  end

  defp valid_ref?(value) when is_atom(value), do: not is_nil(value)
  defp valid_ref?(value) when is_binary(value), do: String.trim(value) != ""
  defp valid_ref?(_value), do: false

  defp fetch_context(context, key) when is_map(context) do
    cond do
      Map.has_key?(context, key) ->
        {:ok, Map.fetch!(context, key)}

      is_atom(key) and Map.has_key?(context, Atom.to_string(key)) ->
        {:ok, Map.fetch!(context, Atom.to_string(key))}

      true ->
        case Enum.find(context, fn {context_key, _value} ->
               is_atom(context_key) and Atom.to_string(context_key) == to_string(key)
             end) do
          {_key, value} -> {:ok, value}
          nil -> :error
        end
    end
  end

  defp fetch_context(_context, _key), do: :error
end
