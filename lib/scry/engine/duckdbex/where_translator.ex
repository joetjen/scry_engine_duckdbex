defmodule Scry.Engine.Duckdbex.WhereTranslator do
  @moduledoc """
  Translates a `Scry.Core.Query.t()`'s own `wheres` into a real SQL
  `WHERE` clause with bound `$1, $2, ...` parameters (DuckDB's own
  positional placeholder syntax -- not SQLite/`scry_engine_exqlite`'s
  `?`), for `Scry.Engine.Duckdbex`'s own `execute/3`. All-or-nothing:
  `translate/2` returns `:error` the moment *any* predicate anywhere in
  the tree can't be translated, never a partial clause silently
  narrowing what DuckDB returns -- there is no downstream
  re-verification left to catch an under-translated (row-dropping)
  predicate.

  A full recursive `{:and, l, r}`/`{:or, l, r}`/`{:not, p}` tree
  translates, not just a flat, implicitly-`AND`ed list of leaves --
  each combinator becomes its own parenthesized SQL group so operator
  precedence can never differ from what the predicate tree itself
  already encodes. Because `$N` (unlike SQLite's positional `?`) is a
  *named* placeholder DuckDB matches against `bind_params`'s own
  index rather than blind left-to-right substitution, every recursive
  helper threads a running placeholder counter through the whole tree
  so each new value gets a globally correct, sequential `$N` the first
  time, rather than being numbered locally per-fragment and needing a
  separate renumbering pass afterward.

  Only `{:cmp, op, [field], value}` and `{:in, [field], values}` leaves
  are candidates, and only when: `field` is a single segment that's
  also a valid, safe-to-interpolate SQL identifier (a multi-segment
  path -- nested/JSON access -- is declined, not translated unchecked);
  `op` is one of `:eq`/`:not_eq`/`:lt`/`:gt`/`:le`/`:ge` (`:match` has
  no native DuckDB equivalent); and every value involved (a literal, or
  a `{:param, name}` resolved against `params`) is a plain string,
  integer, float, boolean, a `DateTime.t()`/`NaiveDateTime.t()` (see
  below), **or** the literal `nil` specifically for `:eq`/`:not_eq` --
  translated to `IS NULL`/`IS NOT NULL`, not a naive `= $N`/`!= $N`
  bound to `NULL` (SQL's own `x = NULL` is always `NULL`, never
  `TRUE`, so a literal translation there would silently change what
  the clause means).

  **Booleans translate here, unlike `scry_engine_exqlite`'s own
  `WhereTranslator`** -- a real, confirmed capability difference, not
  an oversight either side has: DuckDB has a genuine native `BOOLEAN`
  column type (SQLite doesn't), and a bound boolean parameter compared
  against a non-`BOOLEAN` column is a real DuckDB `{:error, "invalid
  type of parameter"}}`, not a silent wrong answer -- confirmed
  directly, not assumed, so there's no correctness risk in allowing it
  through unconditionally the way SQLite's own weaker typing would
  have created.

  **A `DateTime.t()`/`NaiveDateTime.t()` literal binds as a plain
  string** (`DateTime.to_iso8601/1`/`NaiveDateTime.to_string/1`), not
  an epoch integer the way `scry_engine_exqlite`'s own translator picks
  (SQLite has no native timestamp type at all, so that module has to
  invent an on-the-wire representation) -- DuckDB has a real, native
  `TIMESTAMP` type and implicitly casts a bound `VARCHAR` parameter to
  it for comparison, confirmed directly against a real `TIMESTAMP`
  column, not assumed from documentation (binding an epoch integer or
  an Elixir `DateTime`/`NaiveDateTime` struct directly, by contrast,
  both fail with the same "invalid type of parameter" error -- neither
  is a supported native NIF argument type). The compared column must
  still genuinely be `TIMESTAMP`-typed, or DuckDB's own strict
  bound-parameter type check declines the whole query with a real
  `{:query_error, ...}` -- never silently compares the wrong thing.
  """

  alias Scry.Core.Query

  @op_sql %{eq: "=", not_eq: "!=", lt: "<", gt: ">", le: "<=", ge: ">="}
  @identifier ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Returns `{:ok, where_sql, params}` -- `where_sql` is either `""`
  (an empty `wheres`) or a `" WHERE ..."` fragment (leading space
  included, ready to append directly after a table/`GROUP BY` clause),
  `params` the bound values in the same left-to-right order as the
  `$1, $2, ...` placeholders -- or `:error` the moment anything in
  `wheres` doesn't translate.
  """
  @spec translate([Query.predicate()], map()) :: {:ok, String.t(), [term()]} | :error
  def translate(wheres, params) do
    wheres
    |> Enum.reduce_while({:ok, [], 1}, fn predicate, {:ok, acc, n} ->
      case translate_predicate(predicate, params, n) do
        {:ok, sql, bound, next_n} -> {:cont, {:ok, [{sql, bound} | acc], next_n}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, [], _n} ->
        {:ok, "", []}

      {:ok, reversed, _n} ->
        {fragments, param_lists} = reversed |> Enum.reverse() |> Enum.unzip()
        {:ok, " WHERE " <> Enum.join(fragments, " AND "), List.flatten(param_lists)}

      :error ->
        :error
    end
  end

  # `{:cmp, op, lhs, nil}`'s own null-check idiom -- `field = NULL` is
  # always `NULL` in SQL, never `TRUE`, so this is a real, dedicated
  # translation, not the general clause below with `nil` bound as an
  # ordinary parameter.
  defp translate_predicate({:cmp, :eq, [field], nil}, _params, n) do
    if identifier?(field), do: {:ok, "#{field} IS NULL", [], n}, else: :error
  end

  defp translate_predicate({:cmp, :not_eq, [field], nil}, _params, n) do
    if identifier?(field), do: {:ok, "#{field} IS NOT NULL", [], n}, else: :error
  end

  defp translate_predicate({:cmp, op, [field], value}, params, n) do
    with {:ok, sql_op} <- Map.fetch(@op_sql, op),
         true <- identifier?(field),
         {:ok, resolved} <- resolve_value(value, params) do
      {:ok, "#{field} #{sql_op} $#{n}", [resolved], n + 1}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:in, [field], values}, params, n) when is_list(values) do
    with true <- identifier?(field),
         {:ok, resolved} when resolved != [] <- resolve_all(values, params) do
      count = length(resolved)
      placeholders = n |> Range.new(n + count - 1) |> Enum.map_join(", ", &"$#{&1}")
      {:ok, "#{field} IN (#{placeholders})", resolved, n + count}
    else
      _ -> :error
    end
  end

  # `in` against a non-literal-list expr (a field/call expected to
  # resolve to a list at runtime) has no direct SQL translation --
  # declined, not attempted this increment.
  defp translate_predicate({:in, _lhs, _list_expr}, _params, _n), do: :error

  defp translate_predicate({:and, l, r}, params, n) do
    with {:ok, sql_l, params_l, n2} <- translate_predicate(l, params, n),
         {:ok, sql_r, params_r, n3} <- translate_predicate(r, params, n2) do
      {:ok, "(#{sql_l} AND #{sql_r})", params_l ++ params_r, n3}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:or, l, r}, params, n) do
    with {:ok, sql_l, params_l, n2} <- translate_predicate(l, params, n),
         {:ok, sql_r, params_r, n3} <- translate_predicate(r, params, n2) do
      {:ok, "(#{sql_l} OR #{sql_r})", params_l ++ params_r, n3}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:not, p}, params, n) do
    case translate_predicate(p, params, n) do
      {:ok, sql, bound, n2} -> {:ok, "NOT (#{sql})", bound, n2}
      :error -> :error
    end
  end

  # A bare-path/`{:call, ...}`/`{:dot, ...}` `lhs` on a `:cmp` (rather
  # than the `[field]` single-segment shape every clause above already
  # matches) and anything else this module doesn't recognize.
  defp translate_predicate(_other, _params, _n), do: :error

  defp resolve_all(values, params) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case resolve_value(value, params) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp resolve_value({:param, name}, params) do
    case Map.fetch(params, name) do
      {:ok, value} -> bind_value(value)
      :error -> :error
    end
  end

  defp resolve_value(value, _params), do: bind_value(value)

  @doc "Whether `field` is a safe-to-interpolate SQL identifier -- also used by `Scry.Engine.Duckdbex.SqlCompiler`."
  @spec identifier?(term()) :: boolean()
  def identifier?(field), do: is_binary(field) and Regex.match?(@identifier, field)

  @doc """
  `{:ok, bound_value}` for a value with a direct DuckDB bind-parameter
  translation, `:error` otherwise. See this module's own moduledoc, "A
  `DateTime.t()`/`NaiveDateTime.t()` literal binds as a plain string"
  -- DuckDB casts a bound `VARCHAR` parameter to `TIMESTAMP` for a
  comparison, confirmed directly.
  """
  @spec bind_value(term()) :: {:ok, String.t() | integer() | float() | boolean()} | :error
  def bind_value(%DateTime{} = value), do: {:ok, DateTime.to_iso8601(value)}
  def bind_value(%NaiveDateTime{} = value), do: {:ok, NaiveDateTime.to_string(value)}

  def bind_value(value)
      when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value),
      do: {:ok, value}

  def bind_value(_value), do: :error
end
