# Changelog

## Unreleased

- Security: an upsert that writes the tenant column, or has it in its conflict target, changes the
  row that it finds only if that row has the same tenant already, compared byte by byte.
  Otherwise it is a `:cardinality_mismatch`. The adapter
  reports this as `stored_tenants`. Needs the matching `selecto`.
- Security: for a host with several tenants, or without a limit, an insert, update or upsert
  checks that a referenced row has the tenant of the row that refers to it. Needs the matching
  `selecto`.
- Security, breaking: `text_search_rank/3` is refused where required filters limit the table:
  those of the domain or of its `source`, or those that an earlier
  `Selecto.Tenant.require_tenant_filter/2,3` added. BM25 counts the rows of the whole table,
  so the rank told about the hidden ones.
- The details of `:native_write_effects_not_evaluable` name the foreign key whose action the
  write could fire (`:blocked_by`), and those of `:required_data_rule_pending` the field that
  the database's column cannot give the rule (`:fields`).
- Breaking: an update that only the guard of a reference keeps from its rows is a
  `:cardinality_mismatch`, whatever count was expected. Before, it was a success with no rows
  if none was expected. Needs the matching `selecto`.
- Security, breaking: the rank of a text search is refused with `:unsupported_feature` where
  the domain has a `tenant_field`. `bm25` weighs a word by the rows of every tenant, so a rank
  told what others had written. The search itself, and ranks in a domain without a tenant, are
  as before.
- Breaking: an insert whose guard reads a decimal answers `:query_rule_not_evaluable` for a
  number that it cannot compare, such as `"0x10"`, `"NaN"` or an infinity. Before, it was
  `:invalid_value`, which text that is no number still is. Nothing is stored in either case.
- Fixed: a lateral join that a domain without a tenant declares in Elixir, as a query member, is
  carried out again. Newer versions of `selecto` mark such a member, and the adapter refused the
  mark. A child on a tenant's table is refused by `selecto`.
- Fixed: a call that waits for a connection while another process closes it gets
  `{:error, :sqlite_connection_owner_unavailable}`. Before, the waiting process could exit.
- An action that a person has to confirm (`docs/confirmation.md` in `selecto`) is compared,
  row by row, with what they were shown. Needs the matching `selecto`.
- Fixed: a write with a row revision, in a domain with data rules that read the same row,
  is carried out. Before, it was refused with `:ambiguous_candidate_identity`. Needs the
  matching `selecto`.
- Fixed: a cast to a date (`Selecto.Expr.cast(field, :date)`, or a computed column) gives the
  date of a naive datetime. Before, SQLite kept the time, so grouping by day gave one group
  per moment. Text that does not begin with a date gives NULL.
- Breaking: `ROLLUP`, `CUBE` and `GROUPING SETS` place NULL as any other query does and as
  PostgreSQL does: last with `:asc` and first with `:desc`. Before, it was the other way
  round there. The order can name a selected field as `{:field, name}` too.
- Fixed: a single upsert that meets its candidate and transaction rules is stored. Before,
  every one was refused with `:required_data_rule_pending`. Needs the matching `selecto`.
- Breaking: a write or transaction whose `COMMIT` fails without a clear refusal, such as
  an I/O error or a full disk, fails with `:transaction_outcome_unknown`, since the file
  may hold it. Before, it was `:transaction_failed`. A deferred foreign key or a locked
  database at `COMMIT` is a refusal as before.
- Security, breaking: a child written through its parent has to meet the `where` and the `conditions` of that association, as it is stored and as the write leaves it. Otherwise the write is refused with `:cardinality_mismatch`. Before, a closed line could be stored, changed or deleted through an association of the open ones, and an owned set deleted the closed lines that it did not list. Needs the matching `selecto`.
- Security: the statement that updates or deletes a child of a repository's cone contains the association, where that says more than which keys match. Before, a child that another session had taken out of it since the load was still changed. Needs the matching `selecto`.
- Fixed: an update of several rows whose parents are in the same table is checked against the rows as it leaves them. Before, the answer could depend on the order in which SQLite changed them. Needs the matching `selecto`.
- Security, breaking: a write is refused with `:cardinality_mismatch` when the row that it leaves meets the conditions of none of the associations that take its key to different tables, such as a note of type `"vendor"` below a customer. Before, it was stored. Needs the matching `selecto`.
- Breaking: text for a `:json`, `:jsonb` or `:map` column is stored as a JSON string, as on
  PostgreSQL, and so is a date, a time or a decimal. Before, `"x"` was stored as `x`, which is
  no JSON. Give a map or list, not its JSON text: that is now stored as a string too. Text
  that is not valid UTF-8 is refused with `:invalid_value`.
- Fixed: a JSON boolean that is cast to a boolean is 1 or 0. Before, `true` was 0 as well.
- Data rules work on a table with a float, JSON or array column that no rule reads. Before, every update, and every insert that gave such a column a value, was refused with `:required_data_rule_pending`. A rule that reads such a column is still refused.

- Security, breaking: a primary key that the database makes is checked, in the same transaction, against the tables that share it. Before, a new profile could get the `id` of another tenant's user. It is refused with `:cardinality_mismatch`.
- Fixed: a map or list of a JSON or array column is stored as JSON text. Before, a map
  failed with `:transaction_failed`, and a list was stored as its joined elements, so
  `["x"]` became `x`. A boolean of a JSON column is stored as `true` or `false`, not as
  `1` or `0`. Look for such rows with `WHERE NOT json_valid(column)`.
- Breaking: a write refuses, with `:invalid_value`, text that is no number for a float
  column; any value but a boolean, 0 or 1 for a boolean one, so also the text `"true"`;
  a fraction for an integer one; and an atom, date or time for a column of numbers or
  booleans. A `:uuid` column takes only text. Before, SQLite stored them as they were.
- Added: `json_object_agg`, as `json_group_object`. Before, it was refused.
- Results change: set operations, `nullif`, a simple `case_select` and `DISTINCT` inside
  an aggregate compare timestamps as times. See the changelog of selecto.
- Security: the stored row that a data rule or a row revision reads before an update
  is limited to the tenant and the host's limits exactly. Before, the column's
  collation chose it, so the outcome of a rule told what a row of the tenant
  `"ACME"` held to one of `"acme"`. The write itself was exact. Needs the matching
  `selecto`.
- Fixed: a limited insert takes values for `:uuid` columns, decimals written like
  `1e3` or `01`, and values of any type for a column that the limit does not read.
  Before, it was refused with `:query_rule_not_evaluable`, though an update took them.
- Fixed: data rules work on a `:uuid` column declared `UUID`.
- Changed refusal: a limited insert refuses text that is no decimal with
  `:invalid_value`, as every other write does, before with `:query_rule_not_evaluable`.
  Text such as `"1e400"`, which SQLite would store as an infinity, is refused too.
- Results change: columns declared as a date-time compare by time, whatever ISO 8601
  form the text has, in reads and in the predicates of updates and deletes. Before,
  the text was compared: `~U[2024-01-01 00:00:00.000000Z]` missed a stored
  `2024-01-01T00:00:00`. Filters still use an index on the column; `order_by`,
  `group_by`, `min` and `max` on such a column no longer do. See the README and the
  changelog of selecto, whose matching version this needs.
- Fixed: JSON inside a JSON document is a value of it, not a string that holds more
  JSON: `"tags":[1]`, before `"tags":"[1]"`.
- Security: a foreign key guard with `presence: :optional` refuses a key that names
  another tenant's row and takes one that names none, for rows that share the key of
  the row they refer to. Before, such a guard was unknown.
- Security: a host's limit inside an `or` or `not` compares text as it is stored,
  also when the caller filters by one of the same conditions. Before, an update or
  delete could reach rows that differ from the limit in case or trailing spaces.
- Security: the children that a nested write checks are limited to the tenant and
  the host's limits exactly. Before, the column's collation chose them.
- Results change: an insert that a query limits compares text in the query's
  ordinary filters under the column's collation. Before, it compared them exactly
  and refused `"ACTIVE"` for a `NOCASE` column filtered by `"active"`.
- Breaking: a write refuses text that is no time, date, decimal or integer for a
  column of that type, and `NaN` or `Infinity` for a decimal, with
  `:invalid_value`. Before, an update stored `"25:99"` as a time and `"abc"` as a
  decimal.
- Fixed: a limited insert, a nested one included, takes values for `:time` and
  `:utc_datetime` columns. Before, it was refused with `:query_rule_not_evaluable`.
- Fixed: data rules work on a table with a `:time` column, and `min_items`,
  `max_items` and `unique_by` on a tenant's children. Before, every update was
  refused with `:required_data_rule_pending`.
- Security: when a failed statement makes SQLite roll the whole transaction back,
  the adapter refuses the rest of that transaction (`:transaction_aborted`).
  Before, later statements committed one by one, and the connection stayed
  reserved for the process.
- Security: external FTS5 search refuses text with unbalanced parentheses or
  quotes, which could search columns outside the declared ones.
- Security: a guarded foreign key takes only a literal value. The guard checked a
  parameter of an expression, not the value that the expression stores.
- Transaction control has no statement timeout; `busy_timeout` limits it. A lock
  still held after `busy_timeout` is an error instead of an exit.
- Waiting for a connection that another process owns ends after 15 seconds
  (`config :selecto_db_sqlite, acquire_timeout: ms`).
- Added `in_transaction?/1`.
- Breaking: an assigned date or time is stored in UTC in one form, such as
  `2026-01-12T03:00:00`, and an epoch column gets its number. Before, text was
  stored as given, also with an offset, so comparisons missed it. Host-bound
  `created_at` and `modified_at` values use the same form instead of one with a
  space. `docs/read_clocks.md` of selecto says how to find and repair older rows.
- Results change: a computed field that a filter names is compared with a
  `Decimal`, or with numeric text, as a number.
- Security: the tenant guard of a reference takes a list of tenants, so that a write
  under a limit such as `{"tenant_id", {:in, [7, 8]}}` cannot refer to another
  tenant's row. Needs the `selecto` release that sends the list.
- A write that a query limits compares text in the query's ordinary filters under
  the column's collation, as the query does. Only the host's limits and the tenant
  compare it as it is stored. Needs the `selecto` release that tells them apart;
  with an older one, every filter on those columns compares as before.
- The lock file takes `decimal` 3.2.1, which fixes
  [EEF-CVE-2026-137152](https://osv.dev/vulnerability/EEF-CVE-2026-137152): a long
  text could stall the parser. A host's own lock file decides for the host, so
  update `decimal` there too.
- Breaking: updates and deletes compare dates and times as reads do, so they choose the rows that
  a read of the same filter shows: values without an offset in the zone of the
  enforced query, else the host's or UTC, and epoch columns with fractions
  of a second. See the changelog of selecto, and review deletes. Text that only
  compared as text, such as `2026-01-12T00:00`, `2026-01-12 00:00:00 UTC`,
  `2026-01-12T24:00:00`, `2026-01`, `now`, `0044-03-15 BC` and the empty text,
  is refused in these filters, as in reads.
- Results change: a cast of an instant to a date in a computed value gives the
  date. Before, it kept the time.
- A number in a JSON path names an array element or an object key, whichever the
  value there has, in `json_text` computed values, JSON extraction and JSON path
  existence, as on PostgreSQL. Before, it named only an array element, so
  `["a", 0]` on `{"a":{"0":7}}` gave `NULL`. A path may start with an index, as in
  `$[0].name`, which was refused.
- Writes classify a CHECK constraint failure as `:native_constraint_violation`
  with category `:check_violation` (column `nil`), like unique, not-null and
  foreign-key failures. Before, a CHECK failure on a write was an unclassified
  `:execution_failed` adapter failure. Scalar commands, batches and graph rows
  share the one classification. exqlite does not expose SQLite's extended
  result code, so the category comes from the fixed prefix SQLite writes for
  it, anchored at the start of the message; bound values never appear in it.

- SQLite: documented that a `:decimal` field over a `TEXT` or `VARCHAR` column compares as
  text, that an untyped column compares each value by how it was stored, and that a
  `DECIMAL` or `NUMERIC` column reads back as an integer or float. Declare the column
  `DECIMAL` or `NUMERIC`. No behaviour changed.

- Cancelled reads and stream steps finalize their native statements before
  restoring the caller's read-only setting, rolling back and handing the
  connection to another process. A failed restoration quarantines the
  connection; a successful rollback alone does not make it reusable.

- Normalize public read refusals to `%Selecto.Error{code, type, details}` and
  support opaque rollback reasons from the core transaction boundary. Native
  call sites use the core 0.6 `configure!/3` constructor; lazy read failures
  raise `Selecto.Error` directly where streams are supported.

- `days_between` computed values (`julianday(date(...))` of the text-stored
  dates and datetimes) and `:month_ranges` buckets (calendar months ago).
- The double rule follows SQLite's own read of a number (19 significant
  digits, cut): Decimals that SQLite stores as the largest double bind again
  (main stored them); only one SQLite reads as an infinity, or a nonzero one
  it reads as 0.0, refuses. A raw 16-byte :uuid value writes as given again.
- Decimals bind as their text, as before; only a Decimal that overflows a
  double (to an infinity) or a nonzero one that underflows to 0 refuses
  (`parameter_unbindable`), in reads and writes. 1e308,
  1.7976931348623157e308, 1e-308 and 4.9e-324 bind as they did; 19-digit
  integers, shortest forms of doubles and TEXT-column decimals compare and
  store as they did. UUID filters bind the text as given, and text written to
  a `:uuid` field must read as a UUID, as a filter's must.
- Known limitation, as before: an aggregate compared with an integral Decimal
  (`COUNT(*) = Decimal.new(22)`) compares a number with text and matches
  nothing; pass an integer.
- A value SQLite cannot bind faithfully refuses typed (`parameter_unbindable`)
  in reads and writes before it runs: a NaN or infinite Decimal (kept as
  text), a Decimal that overflows a double or underflows to 0, a date or
  datetime outside the years 0 to 9999, and a float special atom. UUID filters bind text (`:uuid_text_storage`). A
  stored value the driver cannot return (a REAL holding +/-Inf) is a typed
  error, and the connection's read guard is restored, instead of an
  ArgumentError that left the connection refusing every later read.
- A failure while a stream is enumerated (a refused stored value, a server
  error, a timeout) raises `Selecto.Error` typed as the non-stream
  read would return it, instead of a RuntimeError carrying only a message.
- A rollup SQLite cannot render, or one on a provider without rollup support,
  refuses typed (`unsupported_feature: :rollup`) through every execute entry
  point instead of raising. A NaN or infinite Decimal param refuses
  `parameter_unbindable` instead of binding as text.
- A LATERAL join outside the bounded correlated row shape refuses typed (`lateral_unsupported`) instead of raising.
- A nested fragment holding a numbered or named parameter (`?NNN`, `:x`, `@x`,
  `$x`), or a `?` without params, refuses typed instead of binding a value of
  the statement around it.
- `analyze_query/2` returns a compile refusal (a nested fragment whose
  placeholders its params do not match) as a typed error instead of raising.
- A raw CTE's text must be plain definitions, comments allowed; every name it
  defines counts (several in one text, comments before them, backtick or
  double-quoted names), and text that does not parse refuses `raw_cte_unparsed`.
  A plain CTE or VALUES list name (letters, digits, underscores, and in any case
  not a word any supported dialect reserves) is written unquoted in its definition and every root and join naming it, so a
  mixed-case list root reads its list and host SQL naming it unquoted reads it
  too. Raw text may be iodata with `{:param, value}` markers; text this adapter
  would lex differently refuses `raw_cte_unparsed` (see the README). A query
  member the read does not use no longer makes every read refuse
  `tenant_scope_missing`. Raw text with Tcl-style `$x(...)`, `@x(...)`, `:x(...)` or `#x(...)` parameters refuses `raw_cte_unparsed`. A raw CTE's `?` (a `?NNN`, `:name`, `@name` or `$name` refuses) placeholders must match its params one to one (none outside literals without params, where one in a string, comment or quoted name stays text; none in a literal with params; no params beside `{:param, value}` markers), or it refuses `raw_cte_params_mismatch` instead of raising or binding a value of the statement around it; a raw CTE inside a subquery join is read in this dialect.
- Only a query's root reads a CTE or VALUES list of its name, and only when its
  domain declares no `source_schema`; joined schemas, through tables and
  declared tables stay tables (`cte_name_collision`). A root named like one of
  its own lists reads the list, even where a table of that name exists. CASE
  subqueries count like filter subqueries; a raw CTE no longer raises `BadMapError`. An embedded query missing its
  required tenant refuses `tenant_scope_missing` instead of raising.
- A table read anywhere in the statement (filter subqueries and declared
  non-association joins included) named like a CTE or VALUES list defined
  anywhere refuses (`cte_name_collision`), and one name defined twice with
  different lists refuses (`cte_name_redefined`) unless the two sit in different
  set members: Selecto's rule on every adapter. A domain rooted on a CTE reads
  the CTE. SQLite shows a body the later CTEs of its `WITH` from any position in
  it, so a body, its subquery or its nested body read a later CTE's rows for a
  table, and a generated closure CTE read a user CTE named like its closure
  table.
- Transaction and rule-projection savepoint names carry a random nonce
  instead of a counter, so a host savepoint can never share one (w3exp5
  item 20).

- TW-09 post-image: a guarded INSERT/UPDATE/UPSERT (`metadata.post_image`)
  returns its rows' keys and re-reads them under the scope in the same
  transaction; a row outside it rolls back with `query_rule_violation`. The
  relation resolves as SQLite resolves the write (temp, then main; a view is
  refused) and the key must be the real rowid, the INTEGER PRIMARY KEY or a
  non-partial unique index over NOT NULL columns, else
  `query_rule_not_evaluable`.

- Apply incoming FK effect admission to connected previews and ordinary writes
  as well as final prepared writes. Refuse automatic DELETE effects unless
  actual scoped native reads prove no references. Preflight every batch/graph
  command and delete-missing cleanup before the first mutation. Refuse TEMP
  target shadows and sibling writes/triggers that invalidate absence evidence;
  preserve nonautomatic constraints and caller transactions.

- Check all final prepared update/upsert commands before business DML or
  prepared preview. Refuse incoming physical `ON UPDATE CASCADE`, `SET NULL`
  and `SET DEFAULT` effects when their referenced key is assigned, including
  assignments added by stored normalizers. Preserve unassigned keys, ordinary
  `NO ACTION`/`RESTRICT` semantics, actual upsert update-field lists and caller
  transactions. Catalog scans are bounded and unavailable evidence refuses.

- Require a proven physical unique parent comparator and agreement of every
  relevant child foreign-key group before graph bindings, empty/nonempty sync,
  collection hydration and individual child snapshots. Preserve safe no-FK
  edges, implicit sole-primary-key references and caller transactions. Refuse
  contradictory/composite foreign keys and partial/expression/differently
  collated unique indexes before business DML or child disclosure.

- Check generated graph edges and protected child snapshots against the physical
  parent and child affinities and built-in collations before hydration or graph
  DML. Refuse unprovable ownership, including mismatched collations, affinities
  and `ANY`, rather than mutate or expose another parent's child.
  Include empty owned-set cleanup and rollback-only prepared previews.
  Governed generated-key graphs require SQLite 3.37+ for catalog admission.
- Preserve SQLite's ASCII-only identifier/type folding when reading physical
  column collations; parse unquoted Unicode and `$` identifiers and refuse a
  catalog whose actual columns lack parsed comparison metadata.

- Add bounded native grouped-prefix rollup lowering through the core's optional
  whole-query adapter callback. Preserve scope, joins, CTE markers, GROUPING masks,
  empty totals and numeric output types; apply final sorting and pagination once.

- Compare JSON containment numbers exactly from original decimal tokens using a
  bundled Apache-2.0 C extension, including integers beyond SQLite's integer
  range. Preserve final duplicate keys, Unicode/NUL keys and strict nested
  shapes; bound parsing and comparison work with explicit resource refusals.
  Package native source and build it with `elixir_make`, install it on newly
  opened or adopted Exqlite connections, and disable loading after setup.
  Include NMake/MSVC and GNU/MinGW DLL builds with explicit initializer exports.
- Correct ordinary JSON object/scalar-array predicates with type-aware null,
  boolean, numeric and text comparisons, object/array guards, empty-object and
  empty-any/all semantics, and recursive object/array containment with bound keys.
- Add computed casts/JSON text/fractional division, ISO calendar/date operations,
  UTC epoch conversion, negative numeric/date/text buckets, ordered/distinct
  aggregates, JSON-backed array predicates and native array rowsets.
- Report connected version/compile options and extension probes, and refuse
  unsupported JSON, FTS5, aggregate-order and calendar-shift operations.
- Preserve read-only query state with serialized per-connection ownership across
  public reads and stream enumeration, including errors and consumer termination.
- Enforce captured-query insert admission using actual storage affinity and
  collation; reject unprovable transforms/defaults/triggers before writes.
- Apply and validate documented connection pragmas, driver modes and native
  extension loading; fail setup on invalid options or failed extensions.
- Add incremental deadline-aware row streams, structured relation/column/key/
  index introspection and SQLite query-plan analysis. Keep legacy adapter-name
  delegates consistent with the public ports.
- Interrupt timed-out SQLite execution, and preserve caller-owned transactions
  with isolated savepoints on success, failure and exception paths.
- Replace the file-backed competing-writer test with shared in-memory lock
  refusal/retry coverage; all SQLite test databases remain in memory.

- `execute_write/3` and `execute_prepared_write/3` refuse a write without the
  `Selecto.Write.Authorization` the governed entry point (`SelectoUpdato`)
  issued for exactly that command, batch or graph, with `:ungoverned_write` and
  no row changed. The raw implementation moved to `execute_write_unsafe/3` and
  `execute_prepared_write_unsafe/3`, for trusted tooling and adapter tests
  only.

- Reject releases containing native ObjectId fields, including unselected fields
  and counts, at capability preflight and direct document compilation.

- Added optional owned object relations with native predicates, tenant-scoped
  parent identity, same-input whole-parent validation, and duplicate-parent
  rejection. Root reads and counts enforce the new object shape refinements.

- Added explicitly granted scalar-array contains/any/all predicates with native
  parameterized JSON membership, strict types, whole-array bounds, and set semantics.
- Validate bounded UTF-8 bytes natively before scalar-array membership, including
  malformed encodings that SQLite can otherwise retain as text.

- Added explicitly granted root count and integer sum/min/max with native SQL
  totals, bounded same-statement validation evidence, and exact empty/null behavior.

- Added an experimental JSON document query adapter for Selecto's source-query
  plan, with exact missing/null behavior, trusted tenant scope, signed cursors
  and verified index-backed root ordering. Existing SQL APIs are unchanged.

## 0.5.0 - 2026-08-14

- Removed renderer aliases for the retired `json_extract_path` and
  `json_extract_path_text` core operations.
- Raised the Selecto baseline to `0.5.0` and implemented the explicit runtime,
  normalized result/error/type, and SQLite-owned dialect-fragment ports.
- Unsupported PostgreSQL-shaped features now fail with structured capability
  evidence instead of inheriting core fallback SQL.
- SQLite now owns portable datetime-format and case-insensitive comparison
  rendering and explicitly rejects unsupported timezone/epoch conversion.

## 0.2.0 - 2026-08-12

- Added runtime-gated portable insert, update, upsert, delete, arbitrary
  `RETURNING`, atomic batch, and generated-key graph support.
- Enabled foreign-key enforcement by default for adapter-opened connections and
  retained domain-governed reference guards in each mutation.
- Added in-memory execution tests covering cardinality rollback, batch rollback,
  generated-key propagation, and reference isolation.
