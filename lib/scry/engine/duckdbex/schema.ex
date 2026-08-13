defmodule Scry.Engine.Duckdbex.Schema do
  @moduledoc """
  DuckDB schema introspection (`PRAGMA table_info`), extracted out of
  `Scry.Engine.Duckdbex` itself so it can be reused by two independent
  consumers: `Scry.Engine.Duckdbex`'s own per-query, transaction-scoped
  `NOT NULL` gate (`Scry.Engine.Duckdbex.execute/3`) and this module's
  own `describe_source/2` (`Scry.Core.EngineBehaviour`'s optional
  callback, consumed by `Scry.Core.TypeCheck.Introspection`).

  **Confirmed directly against a real DuckDB connection, not assumed
  from `scry_engine_exqlite`'s own identically-shaped SQLite query**:
  `PRAGMA table_info('table')` returns the *same six-column shape*
  SQLite's own does -- `cid, name, type, notnull, dflt_value, pk` --
  but `notnull`/`pk` come back as real Elixir **booleans**, not
  `0`/`1` integers the way `Scry.Engine.Exqlite.Schema` pattern-matches
  (DuckDB's own NIF layer reports them natively typed). DuckDB also
  has no `ROWID`/implicit-alias concept at all, so `Scry.Engine.
  Exqlite.Schema`'s own dedicated "a single-column `INTEGER PRIMARY
  KEY` is `NOT NULL` despite `notnull: 0`" exception has nothing to
  port -- a column's own real, declared `notnull` is already the whole
  answer here.

  **No per-`Conn` cache**, unlike `Scry.Engine.Exqlite.Schema` -- see
  `Scry.Engine.Duckdbex.Conn`'s own moduledoc for why (no cheap,
  monotonic "has anything changed" signal to invalidate against, and
  no measured cost yet motivating one).

  **A `PRAGMA table_info` for a table that doesn't exist is a real
  DuckDB `Catalog Error`, confirmed directly** -- unlike SQLite, which
  returns an empty result set indistinguishable from "a real
  zero-column table" (a case that never happens in practice, per
  `Scry.Engine.Exqlite.Schema`'s own reasoning). This module treats
  *any* `table_info` fetch failure the same way that empty-result case
  is already treated there: `verify/3` proceeds (`:ok`), letting
  whatever real query runs next surface its own genuine `{:query_error,
  ...}` for an actually-missing table rather than a misleading
  `{:unsupported, _}` from this check; `describe_source/2` reports
  `{:error, :not_found}`. There is no cheap, non-fragile way to
  distinguish "table genuinely doesn't exist" from a different kind of
  backend failure without parsing DuckDB's own free-text error message
  -- a deliberate simplification, not an oversight, matching this
  module's own single real observed failure mode.
  """

  alias Scry.Core.EngineBehaviour
  alias Scry.Engine.Duckdbex.Conn

  @doc "Fetches `table`'s own `PRAGMA table_info` rows against `conn`."
  @spec table_info(Conn.t(), String.t()) :: {:ok, [list()]} | {:error, term()}
  def table_info(%Conn{conn: conn}, table) do
    case Duckdbex.query(conn, "PRAGMA table_info(#{table})") do
      {:ok, result} ->
        rows = Duckdbex.fetch_all(result)
        :ok = Duckdbex.release(result)
        {:ok, rows}

      {:error, reason} ->
        {:error, {:query_error, reason}}
    end
  end

  @doc """
  Verifies `not_null_columns` are all schema-guaranteed `NOT NULL`
  against `table`'s own real schema via `conn`. Treats a `table_info`
  fetch failure (in practice, always an unknown table) as `:ok` --
  see this module's own moduledoc for why.
  """
  @spec verify(Conn.t(), String.t(), [String.t()]) :: :ok | {:error, term()}
  def verify(_conn, _table, []), do: :ok

  def verify(conn, table, not_null_columns) do
    case table_info(conn, table) do
      {:ok, rows} -> verify_schema(rows, not_null_columns)
      {:error, _reason} -> :ok
    end
  end

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback,
  proper -- converts `source`'s own real `PRAGMA table_info` rows into
  `Scry.Core.EngineBehaviour.introspected_field()`s. `{:error,
  :not_found}` for a source whose schema fetch failed -- see this
  module's own moduledoc for why any failure is treated this way.
  """
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [EngineBehaviour.introspected_field()]} | {:error, :not_found}
  def describe_source(conn, source) do
    case table_info(conn, source) do
      {:ok, []} -> {:error, :not_found}
      {:ok, rows} -> {:ok, Enum.map(rows, &introspected_field/1)}
      {:error, _reason} -> {:error, :not_found}
    end
  end

  defp introspected_field([_cid, name, type, notnull, _dflt, _pk]) do
    %{name: to_string(name), nullable: not notnull, scalar: introspected_scalar(type)}
  end

  # A deliberately honest translation of DuckDB's own real, declared
  # column types into `introspected_field()`'s own scalar vocabulary --
  # DuckDB is statically typed (unlike SQLite's affinity-based system
  # `Scry.Engine.Exqlite.Schema.introspected_scalar/1` translates), so
  # this is a direct type-name match, not a heuristic. `DECIMAL(p,s)`
  # is real-number-typed but reports `:unknown` rather than `:float`:
  # confirmed directly (this package's own moduledoc/tests), a DECIMAL
  # column's own values come back from `duckdbex` as a scaled-integer
  # tuple, not a native Elixir float, so claiming `:float` here would
  # promise a representation this package doesn't actually produce.
  defp introspected_scalar(declared_type) do
    type = declared_type |> to_string() |> String.upcase()

    cond do
      String.starts_with?(type, "DECIMAL") -> :unknown
      integer_type?(type) -> :integer
      type in ~w(FLOAT DOUBLE REAL) -> :float
      type in ~w(VARCHAR CHAR BPCHAR TEXT STRING) -> :string
      type == "BOOLEAN" -> :boolean
      type == "JSON" -> :json
      true -> :unknown
    end
  end

  @integer_types ~w(TINYINT SMALLINT INTEGER BIGINT HUGEINT UTINYINT USMALLINT UINTEGER UBIGINT UHUGEINT)
  defp integer_type?(type), do: type in @integer_types

  defp verify_schema(rows, not_null_columns) do
    guaranteed_not_null =
      rows
      |> Enum.filter(fn [_cid, _name, _type, notnull, _dflt, _pk] -> notnull end)
      |> MapSet.new(fn [_cid, name, _type, _notnull, _dflt, _pk] -> name end)

    if Enum.all?(not_null_columns, &MapSet.member?(guaranteed_not_null, &1)) do
      :ok
    else
      {:error, {:unsupported, {:nullable_column, not_null_columns}}}
    end
  end
end
