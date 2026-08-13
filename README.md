# scry_engine_duckdbex

A real, kind-independent [`Scry.Core.EngineBehaviour`](https://github.com/joetjen/scry_core)
implementation over [DuckDB](https://duckdb.org/), via the
[`duckdbex`](https://hex.pm/packages/duckdbex) driver. A single
authoritative `execute/3` compiles the *entire* flat query --
`WHERE`/`GROUP BY`/aggregates/`ORDER BY`/`DISTINCT`/`LIMIT`/`OFFSET`/
projection -- into one native SQL statement, all or nothing: either
the whole query is genuinely correct as native SQL, or `execute/3`
declines it with a clean `{:error, {:unsupported, detail}}` and no
attempt is made.

Kind-independent by construction, like every engine in this family: it
only ever sees the `source`/`Scry.Core.Query.t()` shapes already
produced once any kind-specific vocabulary has been lowered away.

Source: <https://github.com/joetjen/scry_engine_duckdbex>. Specs live
in the separate [`scry`](https://github.com/joetjen/scry) repository;
the behaviour this implements lives in
[`scry_core`](https://github.com/joetjen/scry_core).

## Usage

```elixir
{:ok, conn} = Scry.Engine.Duckdbex.Conn.open("path/to/app.duckdb")
# or Scry.Engine.Duckdbex.Conn.open() for an in-memory database

{:ok, query} = Scry.Core.parse(~s(SELECT users WHERE id = 1 { name }))
{:ok, cursor} = Scry.Core.Executor.run(query, Scry.Engine.Duckdbex, conn)
rows = Scry.Core.Cursor.to_list(cursor)
# rows == [%{"name" => "Alice"}]

Scry.Engine.Duckdbex.Conn.close(conn)
```

`Conn.open/1` is meant to be called once and the resulting connection
reused across many `execute/3` calls. Creating tables, indexes, and
schema is entirely the caller's own job; this package is schema-
agnostic and issues nothing but `SELECT`/`PRAGMA table_info`
statements.

## What's genuinely different from `scry_engine_exqlite` (this package's own closest sibling)

Confirmed directly against a real DuckDB connection, not assumed from
SQLite-adapter parity:

- **DuckDB is statically, per-column typed**, and its own
  bound-parameter binding is strict -- binding a string against an
  `INTEGER` column, an integer against a `BOOLEAN` column, or a float
  against an `INTEGER` column each fail outright with a real DuckDB
  error, never silently coerce to a wrong comparison the way SQLite's
  own affinity-based typing can. This package's `SqlCompiler`
  therefore collects no schema-level type-affinity checks at all --
  `scry_engine_exqlite`'s own equivalent exists specifically because
  property testing found real SQLite coercion bugs that DuckDB simply
  doesn't have. The `NOT NULL` check is still real and still needed
  (SQL's own `WHERE`/aggregate semantics silently skip `NULL`
  regardless of type strictness), verified in the same transaction as
  the compiled query.
- **Placeholders are `$1, $2, ...`** (positional, dollar-numbered), not
  SQLite's `?`.
- **A bare `OFFSET n` with no `LIMIT` compiles and runs directly** --
  no `LIMIT -1 OFFSET n` workaround needed.
- **`PRAGMA table_info('table')` returns the identical six-column
  shape** SQLite's own does, but `notnull`/`pk` come back as real
  Elixir booleans, and an unknown table is a real `Catalog Error`, not
  an empty result set.
- **Booleans and native `DateTime.t()`/`NaiveDateTime.t()` literals
  both translate directly** in `WhereTranslator` -- DuckDB has real
  native `BOOLEAN`/`TIMESTAMP` column types, unlike SQLite. A
  `DateTime`/`NaiveDateTime` binds as a plain ISO-8601-ish string;
  DuckDB casts a bound `VARCHAR` parameter to `TIMESTAMP` for
  comparison, confirmed directly.

### A stated scope limit, not silently mishandled

Row values for a `DECIMAL`, `HUGEINT`, `TIMESTAMP`, or other
DuckDB-specific column type pass straight through as whatever
`duckdbex` itself returns for them (a scaled-integer/precision/scale
tuple for `DECIMAL`, a `{upper, lower}` tuple for `HUGEINT`, ...) --
this package does not convert any of these into a more Scry-native
shape this increment. An ordinary `INTEGER`/`BIGINT`/`DOUBLE`/
`VARCHAR`/`BOOLEAN` column -- the only literal types Scry's own
grammar can bind a `WHERE` value as in the first place -- already
comes back as the expected native Elixir type with no conversion
needed.

### What gets pushed down

Same eligible-shape list `scry_engine_exqlite`'s own README documents:
every `select` item a bare field (or, for a `GROUP BY` query, one of
`sum`/`avg`/`count`/`min`/`max`/`count(distinct ...)` over a bare
field), `wheres` translating fully, and no `HAVING`/`ROLLUP`/`CUBE`/
window function/nested `SELECT`/`WITH`-bound source. A nested/
correlated `SELECT` body item or a `WITH`-bound source is delegated
whole to `Scry.Core.QueryOps.run_document/4` instead, recursing back
into this same module's `execute/3` for each flat leaf it resolves.

## Installation

```elixir
def deps do
  [
    {:scry_engine_duckdbex, "~> 0.1.0"}
  ]
end
```

## Documentation

Documentation is generated with [ExDoc](https://github.com/elixir-lang/ex_doc):

- Released versions are published to [HexDocs](https://hexdocs.pm) once the
  package ships, at <https://hexdocs.pm/scry_engine_duckdbex>.
