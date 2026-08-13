defmodule Scry.Engine.Duckdbex do
  @moduledoc """
  A real, kind-independent `Scry.Core.EngineBehaviour` implementation
  over [DuckDB](https://duckdb.org/), via the `duckdbex` driver.
  `execute/3` compiles the *entire* flat query -- `WHERE`/`GROUP BY`/
  aggregates/`ORDER BY`/`DISTINCT`/`LIMIT`/`OFFSET`/projection -- into
  one native SQL statement via `Scry.Engine.Duckdbex.SqlCompiler`, all
  or nothing: a query shape it can't fully translate is a clean
  `{:error, {:unsupported, detail}}`, never a partial pushdown finished
  off in Elixir -- the same posture `scry_engine_exqlite` (its own
  closest sibling, an embedded, zero-ops SQL engine needing no server
  to stand up) already established for SQLite.

  **What's genuinely different from `scry_engine_exqlite`, confirmed
  directly against a real DuckDB connection rather than assumed from
  its similarity to SQLite:**

  - DuckDB is statically, per-column typed, and its own bound-parameter
    binding is strict -- binding a string against an `INTEGER` column,
    an integer against a `BOOLEAN` column, or a float against an
    `INTEGER` column each fail outright with a real DuckDB error,
    never silently coerce to a wrong comparison the way SQLite's own
    affinity-based typing can. `Scry.Engine.Duckdbex.SqlCompiler`
    therefore collects no `type_checks`/schema-level type-affinity
    verification at all (unlike `scry_engine_exqlite`'s own, built
    after property testing found real SQLite coercion bugs) -- a
    genuine type mismatch here already surfaces as this module's own
    honest `{:query_error, ...}`, with nothing a pre-flight check
    would add. The `NOT NULL` check is still real and still needed,
    independent of type strictness -- SQL's own `WHERE`/aggregate
    semantics silently skip a `NULL` value regardless of how strict
    the type system around it is.
  - DuckDB's own placeholder syntax is `$1, $2, ...` (positional,
    dollar-numbered), not SQLite's `?`.
  - DuckDB accepts a bare `OFFSET n` with no `LIMIT` clause at all,
    unlike SQLite (`scry_engine_exqlite`'s own `LIMIT -1 OFFSET n`
    workaround has nothing to port here).
  - `PRAGMA table_info('table')` returns the identical six-column
    shape SQLite's own does, but `notnull`/`pk` come back as real
    Elixir booleans, not `0`/`1` integers, and a table that doesn't
    exist is a real DuckDB `Catalog Error`, not an empty result set --
    `Scry.Engine.Duckdbex.Schema`'s own moduledoc has the full account.
  - Booleans and native `DateTime.t()`/`NaiveDateTime.t()` literals
    both translate directly in `Scry.Engine.Duckdbex.WhereTranslator`
    (a real native `BOOLEAN`/`TIMESTAMP` column type exists here,
    unlike SQLite) -- that module's own moduledoc has the full account
    of exactly how each binds.

  **A stated scope limit, not silently mishandled**: row values for a
  `DECIMAL`, `HUGEINT`, `TIMESTAMP`, or other DuckDB-specific column
  type pass straight through as whatever `duckdbex` itself returns for
  them (a scaled-integer/precision/scale tuple for `DECIMAL`, a
  `{upper, lower}` tuple for `HUGEINT`, a nested `{{y, m, d}, {h, mi,
  s, us}}` tuple for `TIMESTAMP`, confirmed directly against a real
  query) -- this package does not convert any of these into a more
  Scry-native shape (a float, a plain integer, a `NaiveDateTime.t()`)
  this increment. An ordinary `INTEGER`/`BIGINT`/`DOUBLE`/`VARCHAR`/
  `BOOLEAN` column (the common case, and the only literal types Scry's
  own grammar can bind a `WHERE` value as in the first place) already
  comes back as the expected native Elixir type with no conversion
  needed.

  Rows come back as `Scry.Core.Row.t()` values for this direct,
  wholly-pushed-down path (a nested/correlated `SELECT`/`WITH`-bound
  source still returns plain maps -- delegated to `Scry.Core.QueryOps.
  run_document/4`), the same reasoning `Scry.Engine.Exqlite`'s own
  moduledoc already gives for not building a brand-new string-keyed
  map per row.

  **A mid-stream DuckDB failure raises, rather than returning an error
  tuple** -- once `execute/3` has already returned `{:ok, stream}`,
  `Stream.resource/3`'s own generator protocol has no error channel
  left to signal through; this only affects the lazy, unfiltered
  (`not_null_columns: []`) path, since the `NOT NULL`-checked path
  always fetches eagerly, inside its own transaction, before returning
  anything to the caller at all.

  Table (and column) names are validated against a plain SQL-identifier
  pattern before ever being interpolated into a SQL string -- every
  *value* is always bound via a real `$N` placeholder, never
  string-interpolated. Index creation, schema, and connection lifecycle
  are deliberately not this module's job: `Scry.Engine.Duckdbex.Conn.
  open/1` opens a connection once, reused across as many `execute/3`
  calls as the caller likes.
  """

  @behaviour Scry.Core.EngineBehaviour

  alias Scry.Core.{CombinedQuery, EngineBehaviour, Query, QueryOps, Row}
  alias Scry.Engine.Duckdbex.{Conn, Schema, SqlCompiler}

  @impl true
  def execute(conn, %CombinedQuery{} = combined, params),
    do: QueryOps.run_document(conn, combined, params, __MODULE__)

  def execute(%Conn{} = conn, %Query{source: source} = query, params) do
    if Enum.any?(query.select, &match?(%Query{}, &1)) or with_bound_source?(query) do
      QueryOps.run_document(conn, query, params, __MODULE__)
    else
      case SqlCompiler.compile(query, params) do
        {:ok, %{not_null_columns: []} = compiled} ->
          run_sql(conn, compiled)

        {:ok, compiled} ->
          [table] = source
          run_sql_with_schema_check(conn, table, compiled)

        {:error, _} = error ->
          error
      end
    end
  end

  defp with_bound_source?(%Query{source: [name], with_bindings: with_bindings}),
    do: Map.has_key?(with_bindings, name)

  defp with_bound_source?(_query), do: false

  defp run_sql(%Conn{conn: c}, %{sql: sql, bind_params: bind_params}) do
    with {:ok, result} <- Duckdbex.query(c, sql, bind_params),
         {:ok, index} <- row_index(result) do
      {:ok, rows_stream(result, index)}
    else
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  # The schema check and the compiled query itself run inside one
  # transaction, so a schema change on another connection between an
  # isolated check and the query can't let a real `NULL` slip through
  # `Scry.Engine.Duckdbex.SqlCompiler`'s own `not_null_columns`
  # guarantee would otherwise have caught. Always `COMMIT`, never
  # `ROLLBACK` -- read-only for its entire duration, nothing to undo.
  defp run_sql_with_schema_check(%Conn{conn: c} = conn, table, compiled) do
    with :ok <- Duckdbex.begin_transaction(c) do
      result =
        case Schema.verify(conn, table, compiled.not_null_columns) do
          :ok -> run_sql_eager(conn, compiled)
          {:error, _} = error -> error
        end

      :ok = Duckdbex.commit(c)
      result
    else
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  # Eager, not the lazy `rows_stream/2` used elsewhere -- the
  # surrounding transaction must not still be open by the time this
  # returns, so every row is drained and the result released before
  # `COMMIT` runs.
  defp run_sql_eager(%Conn{conn: c}, %{sql: sql, bind_params: bind_params}) do
    with {:ok, result} <- Duckdbex.query(c, sql, bind_params),
         {:ok, index} <- row_index(result),
         {:ok, rows} <- fetch_rows(result, &Duckdbex.fetch_all/1) do
      :ok = Duckdbex.release(result)
      {:ok, Enum.map(rows, &Row.new(index, &1))}
    else
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback
  -- delegates straight to `Scry.Engine.Duckdbex.Schema.describe_source/2`.
  """
  @impl true
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [EngineBehaviour.introspected_field()]} | {:error, :not_found}
  def describe_source(conn, source), do: Schema.describe_source(conn, source)

  defp rows_stream(result, index) do
    Stream.resource(
      fn -> :more end,
      fn
        :done ->
          {:halt, :done}

        :more ->
          case Duckdbex.fetch_chunk(result) do
            [] -> {:halt, :done}
            rows when is_list(rows) -> {Enum.map(rows, &Row.new(index, &1)), :more}
            {:error, reason} -> raise "DuckDB fetch_chunk failed mid-stream: #{inspect(reason)}"
          end
      end,
      fn _state -> Duckdbex.release(result) end
    )
  end

  defp row_index(result) do
    case Duckdbex.columns(result) do
      cols when is_list(cols) -> {:ok, cols |> Enum.map(&to_string/1) |> Row.build_index()}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_rows(result, fetch_fun) do
    case fetch_fun.(result) do
      rows when is_list(rows) -> {:ok, rows}
      {:error, _reason} = error -> error
    end
  end
end
