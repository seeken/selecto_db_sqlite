defmodule SelectoDBSQLite.ConnectionOwner do
  @moduledoc false
  use GenServer

  # One monitored, reentrant lease spans each complete transaction, query guard
  # or raw BEGIN/SAVEPOINT. A per-process depth counter alone cannot establish
  # connection ownership. Callbacks still execute in their caller's process.
  # SQLite can end a whole transaction by itself when a statement fails (an
  # interrupted write, a full disk, ON CONFLICT ROLLBACK). Later statements
  # would then commit one by one, so such a frame is marked aborted and takes
  # nothing but the commands that unwind it.
  @control_commands ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"]
  @acquire_timeout 15_000

  def run(connection, operation) do
    with :ok <- acquire(connection) do
      try do
        operation.()
      after
        release(connection)
      end
    end
  end

  @doc "Takes the lease; refuses a frame that SQLite has already rolled back."
  def acquire(connection) do
    case lease(connection) do
      {:ok, :live} ->
        :ok

      {:ok, :aborted} ->
        release(connection)
        {:error, aborted_error()}

      {:error, _reason} = error ->
        error
    end
  end

  # The coordinator times the wait itself: a caller that gave up on its own
  # would stay queued and be granted a lease that it never releases.
  defp lease(connection) do
    with {:ok, owner} <- coordinator(connection) do
      request(owner, {:acquire, self(), acquire_timeout()})
    end
  end

  defp acquire_timeout do
    case Application.get_env(:selecto_db_sqlite, :acquire_timeout, @acquire_timeout) do
      timeout when is_integer(timeout) and timeout >= 0 -> timeout
      _invalid -> @acquire_timeout
    end
  end

  @doc """
  How the calling process relates to the tracked transaction: `:held` (also
  when aborted), `:other` when another process owns the connection, or `:none`.
  """
  def transaction(connection) do
    case call(connection, {:transaction, self()}) do
      relation when relation in [:held, :other, :none] -> relation
      {:error, _unavailable} -> :none
    end
  end

  @doc "Marks the caller's frame aborted when a failure ended its transaction."
  def failed(connection), do: call(connection, {:failed, self(), nil})

  @doc "The leading transaction-control keyword of a statement, or nil."
  def control_command(sql) do
    with [_, word] <-
           Regex.run(~r/\A(?:\s|;|--[^\n]*(?:\n|\z)|\/\*[\s\S]*?\*\/)*+([A-Za-z]+)/, sql),
         command = String.upcase(word, :ascii),
         true <- command in @control_commands do
      command
    else
      _ -> nil
    end
  end

  def release(connection), do: call(connection, {:release, self()})
  def invalidate(connection), do: call(connection, {:invalidate, self()})

  def forget_statement(connection, statement),
    do: call(connection, {:forget_statement, self(), statement})

  def task(connection, statement, timeout, operation) do
    # The worker cannot enter its NIF until its lease owns both the process
    # and the statement that must be finalized if the caller is killed.
    task =
      Task.async(fn ->
        receive do
          :run -> operation.()
        end
      end)

    try do
      case call(connection, {:watch_task, self(), task.pid, statement}) do
        :ok ->
          send(task.pid, :run)

          case Task.yield(task, timeout) do
            {:ok, _} = result ->
              result

            nil ->
              Exqlite.Sqlite3.interrupt(connection)
              Task.shutdown(task)
              nil
          end

        {:error, _reason} = refused ->
          {:ok, refused}
      end
    after
      if Process.alive?(task.pid) do
        Exqlite.Sqlite3.interrupt(connection)
        Task.shutdown(task, :brutal_kill)
      end

      call(connection, {:unwatch_task, self(), task.pid})
    end
  end

  def statement(connection, sql, operation) do
    with {:ok, frame} <- lease(connection) do
      try do
        if frame == :aborted,
          do: call(connection, {:unwind, self(), sql}),
          else: tracked_statement(connection, sql, operation)
      after
        release(connection)
      end
    end
  end

  defp tracked_statement(connection, sql, operation) do
    result = operation.()

    case result do
      {:ok, _} -> call(connection, {:statement, self(), sql})
      _failure -> call(connection, {:failed, self(), sql})
    end

    result
  end

  def close(connection) do
    case :global.whereis_name({__MODULE__, connection}) do
      :undefined -> :ok
      pid -> GenServer.stop(pid, :normal, :infinity)
    end
  end

  defp call(connection, message) do
    case :global.whereis_name({__MODULE__, connection}) do
      :undefined -> {:error, :sqlite_connection_owner_unavailable}
      pid -> request(pid, message)
    end
  end

  # The owner can end between the lookup and its answer, when the connection
  # closes. For the caller it is then as gone as one that was not found.
  defp request(owner, message) do
    GenServer.call(owner, message, :infinity)
  catch
    :exit, {_reason, {GenServer, :call, _arguments}} ->
      {:error, :sqlite_connection_owner_unavailable}
  end

  defp coordinator(connection) do
    case GenServer.start(__MODULE__, connection, name: {:global, {__MODULE__, connection}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      error -> error
    end
  end

  @impl true
  def init(connection),
    do: {:ok, %{connection: connection, owner: nil, queue: :queue.new(), broken: false}}

  @impl true
  def handle_call({:acquire, _pid, _timeout}, _from, %{broken: true} = state),
    do: {:reply, {:error, :sqlite_connection_state_unavailable}, state}

  def handle_call({:acquire, pid, _timeout}, _from, %{owner: %{pid: pid} = owner} = state) do
    frame = if owner.aborted, do: :aborted, else: :live
    {:reply, {:ok, frame}, %{state | owner: %{owner | depth: owner.depth + 1}}}
  end

  def handle_call({:acquire, pid, _timeout}, _from, %{owner: nil} = state),
    do: {:reply, {:ok, :live}, grant(state, pid)}

  def handle_call({:acquire, pid, timeout}, from, state) do
    timer = Process.send_after(self(), {:acquire_timeout, from}, timeout)
    {:noreply, %{state | queue: :queue.in({pid, from, timer}, state.queue)}}
  end

  def handle_call({:transaction, pid}, _from, %{owner: %{pid: pid} = owner} = state),
    do: {:reply, if(tracked?(owner), do: :held, else: :none), state}

  def handle_call({:transaction, _pid}, _from, %{owner: nil} = state),
    do: {:reply, :none, state}

  def handle_call({:transaction, _pid}, _from, state), do: {:reply, :other, state}

  def handle_call({:release, pid}, _from, %{owner: %{pid: pid} = owner} = state) do
    state = %{state | owner: %{owner | depth: owner.depth - 1}}
    {:reply, :ok, maybe_handoff(state)}
  end

  def handle_call({:statement, pid, sql}, _from, %{owner: %{pid: pid} = owner} = state),
    do: {:reply, :ok, %{state | owner: track_boundary(owner, sql)}}

  def handle_call({:failed, pid, sql}, _from, %{owner: %{pid: pid} = owner} = state) do
    owner =
      cond do
        not tracked?(owner) or in_transaction?(state.connection) -> owner
        # A failed ROLLBACK that left no transaction has unwound the frame.
        full_rollback?(owner, sql) -> track_boundary(owner, sql)
        true -> %{owner | aborted: true}
      end

    {:reply, :ok, %{state | owner: owner}}
  end

  # The transaction is gone, so nothing here reaches SQLite: ROLLBACK confirms
  # that, and every other command fails, a COMMIT included. The commands that
  # close a frame still close it, so the lease ends with the last one.
  def handle_call({:unwind, pid, sql}, _from, %{owner: %{pid: pid} = owner} = state) do
    reply =
      if full_rollback?(owner, sql),
        do: {:ok, %{columns: [], rows: [], num_rows: 0, metadata: %{}}},
        else: {:error, aborted_error()}

    owner =
      if control_command(sql) in ["COMMIT", "END", "ROLLBACK", "RELEASE"],
        do: track_boundary(owner, sql),
        else: owner

    {:reply, reply, %{state | owner: %{owner | aborted: tracked?(owner)}}}
  end

  def handle_call(
        {:watch_task, pid, _task, _statement},
        _from,
        %{owner: %{pid: pid, aborted: true}} = state
      ),
      do: {:reply, {:error, aborted_error()}, state}

  def handle_call(
        {:watch_task, pid, task, statement},
        _from,
        %{owner: %{pid: pid} = owner} = state
      ),
      do:
        {:reply, :ok,
         %{
           state
           | owner: %{owner | task: task, statements: MapSet.put(owner.statements, statement)}
         }}

  def handle_call(
        {:unwatch_task, pid, task},
        _from,
        %{owner: %{pid: pid, task: task} = owner} = state
      ),
      do: {:reply, :ok, %{state | owner: %{owner | task: nil}}}

  def handle_call(
        {:forget_statement, pid, statement},
        _from,
        %{owner: %{pid: pid} = owner} = state
      ),
      do:
        {:reply, :ok,
         %{state | owner: %{owner | statements: MapSet.delete(owner.statements, statement)}}}

  def handle_call({:invalidate, pid}, _from, %{owner: %{pid: pid}} = state),
    do: {:reply, :ok, %{state | broken: true}}

  def handle_call(_message, _from, state),
    do: {:reply, {:error, :sqlite_connection_owner_mismatch}, state}

  @impl true
  def handle_info(
        {:DOWN, monitor, :process, pid, _reason},
        %{owner: %{pid: pid, monitor: monitor}} = state
      ) do
    {:noreply, handoff(recover(state))}
  end

  # A grant cancels the timer, but its message may already be on the way; the
  # caller is then no longer queued and nothing is sent.
  def handle_info({:acquire_timeout, from}, state) do
    {expired, waiting} =
      state.queue |> :queue.to_list() |> Enum.split_with(&(elem(&1, 1) == from))

    for _entry <- expired, do: GenServer.reply(from, {:error, acquire_timeout_error()})
    {:noreply, %{state | queue: :queue.from_list(waiting)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.owner, do: recover(state)

    for {_pid, from, _timer} <- :queue.to_list(state.queue),
        do: GenServer.reply(from, {:error, :sqlite_connection_closed})

    :ok
  end

  defp grant(state, pid),
    do: %{
      state
      | owner: %{
          pid: pid,
          monitor: Process.monitor(pid),
          depth: 1,
          begun: false,
          aborted: false,
          savepoints: [],
          task: nil,
          statements: MapSet.new()
        }
    }

  defp maybe_handoff(
         %{broken: true, owner: %{depth: 0, begun: begun, savepoints: savepoints} = owner} = state
       )
       when begun or savepoints != [] do
    # An invalidated callback cannot COMMIT or RELEASE after catching its read
    # failure. Unwind the live frame here without granting any new operation.
    Process.demonitor(owner.monitor, [:flush])
    handoff(recover(state))
  end

  defp maybe_handoff(%{owner: %{depth: 0, begun: false, savepoints: []} = owner} = state) do
    Process.demonitor(owner.monitor, [:flush])
    handoff(%{state | owner: nil})
  end

  defp maybe_handoff(state), do: state

  defp handoff(state) do
    case :queue.out(state.queue) do
      {:empty, _} ->
        state

      {{:value, {pid, from, timer}}, queue} ->
        Process.cancel_timer(timer)
        state = %{state | queue: queue}

        cond do
          not Process.alive?(pid) ->
            handoff(state)

          state.broken ->
            GenServer.reply(from, {:error, :sqlite_connection_state_unavailable})
            handoff(state)

          true ->
            GenServer.reply(from, {:ok, :live})
            grant(state, pid)
        end
    end
  end

  defp recover(state) do
    Exqlite.Sqlite3.interrupt(state.connection)
    await_task(state.owner.task)

    # DOWN is a BEAM lifecycle event, not a native-resource barrier. Release
    # every statement explicitly; the subsequent guarded native calls wait
    # for the connection mutex and any deferred finalization before handoff.
    releases = Enum.map(state.owner.statements, &Exqlite.Sqlite3.release(state.connection, &1))
    released = Enum.all?(releases, &(&1 == :ok))

    # Restore a dead reader's query_only state before rolling back or handing
    # the connection to a writer. Both coordinators monitor the same caller.
    guard_result = SelectoDBSQLite.QueryGuard.close(state.connection)
    result = Exqlite.Sqlite3.execute(state.connection, "ROLLBACK")

    healthy =
      released and guard_result == :ok and
        (result == :ok or result == {:error, "cannot rollback - no transaction is active"})

    %{state | owner: nil, broken: not healthy}
  end

  defp await_task(nil), do: :ok

  defp await_task(task) do
    monitor = Process.monitor(task)
    Process.exit(task, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^task, _reason} -> :ok
    end
  end

  defp tracked?(owner), do: owner.begun or owner.savepoints != []

  defp in_transaction?(connection),
    do: Exqlite.Sqlite3.transaction_status(connection) == {:ok, :transaction}

  # ROLLBACK, but not ROLLBACK TO a savepoint.
  defp full_rollback?(_owner, nil), do: false

  defp full_rollback?(owner, sql) do
    control_command(sql) == "ROLLBACK" and
      not tracked?(track_boundary(%{owner | begun: true}, sql))
  end

  defp aborted_error do
    Selecto.Error.query_error(
      "SQLite rolled the transaction back after a failed statement",
      nil,
      [],
      %{adapter: :sqlite, category: :transaction_aborted}
    )
  end

  defp acquire_timeout_error do
    Selecto.Error.timeout_error("SQLite connection is held by another process", %{
      adapter: :sqlite,
      category: :connection_acquire_timeout
    })
  end

  defp track_boundary(owner, sql) do
    if control_command(sql), do: track_control(owner, sql), else: owner
  end

  # Track successful transaction control routed through the adapter. Preserve
  # quoted names and skip comments between tokens (not inside quoted names).
  # Direct Exqlite calls are trusted host seams and require host serialization.
  defp track_control(owner, sql) do
    tokens =
      Regex.scan(
        ~r/--[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\/|"(?:[^"]|"")*"|'(?:[^']|'')*'|`(?:[^`]|``)*`|\[[^\]]*\]|[^\s;"'`\[\]\/-]+|[^\s;]/,
        sql
      )
      |> List.flatten()
      |> Enum.reject(&(String.starts_with?(&1, "--") or String.starts_with?(&1, "/*")))

    case tokens do
      [command | rest] -> track_command(owner, String.upcase(command, :ascii), rest)
      _ -> owner
    end
  end

  defp track_command(owner, "BEGIN", _), do: %{owner | begun: true}

  defp track_command(owner, command, _) when command in ["COMMIT", "END"],
    do: %{owner | begun: false, savepoints: []}

  defp track_command(owner, "SAVEPOINT", [name | _]),
    do: %{owner | savepoints: [savepoint_name(name) | owner.savepoints]}

  defp track_command(owner, "RELEASE", rest),
    do: release_savepoint(owner, optional_keyword(rest, "SAVEPOINT"))

  defp track_command(owner, "ROLLBACK", rest) do
    case optional_keyword(rest, "TRANSACTION") do
      [word | more] ->
        if String.upcase(word, :ascii) == "TO",
          do: rollback_to(owner, optional_keyword(more, "SAVEPOINT")),
          else: %{owner | begun: false, savepoints: []}

      [] ->
        %{owner | begun: false, savepoints: []}
    end
  end

  defp track_command(owner, _, _), do: owner

  defp optional_keyword([word | rest] = tokens, expected),
    do: if(String.upcase(word, :ascii) == expected, do: rest, else: tokens)

  defp optional_keyword([], _), do: []

  defp release_savepoint(owner, [name | _]) do
    remaining = Enum.drop_while(owner.savepoints, &(&1 != savepoint_name(name)))
    %{owner | savepoints: Enum.drop(remaining, 1)}
  end

  defp release_savepoint(owner, _), do: owner

  defp rollback_to(owner, [name | _]),
    do: %{owner | savepoints: Enum.drop_while(owner.savepoints, &(&1 != savepoint_name(name)))}

  defp rollback_to(owner, _), do: owner

  defp savepoint_name(name) do
    unquoted =
      case name do
        "\"" <> rest -> rest |> String.trim_trailing("\"") |> String.replace("\"\"", "\"")
        "'" <> rest -> rest |> String.trim_trailing("'") |> String.replace("''", "'")
        "`" <> rest -> rest |> String.trim_trailing("`") |> String.replace("``", "`")
        "[" <> rest -> String.trim_trailing(rest, "]")
        _ -> name
      end

    String.downcase(unquoted, :ascii)
  end
end
