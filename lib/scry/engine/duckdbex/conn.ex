defmodule Scry.Engine.Duckdbex.Conn do
  @moduledoc """
  Wraps an already-open DuckDB `db()`/`connection()` pair -- opened
  once via `open/2` and meant to be reused across many `Scry.Engine.
  Duckdbex.execute/3` calls, matching the connection/config struct
  every real adapter exposes (impl_spec.md §2). `duckdbex`'s own API
  splits a database handle (`Duckdbex.db()`) from a connection handle
  (`Duckdbex.connection()`, created *from* a `db()`) -- every query
  call takes the connection, not the database, but the database
  reference is kept alive here too (holding only the connection would
  let the database itself be garbage collected out from under it).

  Unlike `Scry.Engine.Exqlite.Conn`, there is no schema cache here --
  DuckDB has no single, cheap, monotonic "has anything changed"
  counter the way SQLite's own `PRAGMA schema_version` is (this
  package's own `Schema` module re-runs `PRAGMA table_info` on every
  check), a deliberate, honest scope reduction rather than a port of
  every optimization `scry_engine_exqlite` happened to need: that
  package's own caching was added in response to a measured benchmark
  cost, and no equivalent measurement motivates one here yet.

  `close/1` releases both handles explicitly when the caller is done
  with them -- nothing about this struct closes either on its own (no
  finalizer, no linked process); the caller owns its own connection
  lifecycle, same as any other database client library.
  """

  @type t :: %__MODULE__{db: Duckdbex.db(), conn: Duckdbex.connection()}

  defstruct db: nil, conn: nil

  @doc """
  Opens `path` (an existing DuckDB database file, created if it
  doesn't exist yet) and wraps the resulting connection. Pass `nil`
  (the default) for an in-memory database instead.
  """
  @spec open(String.t() | nil) :: {:ok, t()} | {:error, term()}
  def open(path \\ nil) do
    with {:ok, db} <- do_open(path),
         {:ok, conn} <- Duckdbex.connection(db) do
      {:ok, %__MODULE__{db: db, conn: conn}}
    end
  end

  defp do_open(nil), do: Duckdbex.open()
  defp do_open(path) when is_binary(path), do: Duckdbex.open(path)

  @doc "Closes the wrapped connection and database handle."
  @spec close(t()) :: :ok
  def close(%__MODULE__{db: db, conn: conn}) do
    :ok = Duckdbex.release(conn)
    :ok = Duckdbex.release(db)
  end
end
