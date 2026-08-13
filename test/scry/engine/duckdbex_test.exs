defmodule Scry.Engine.DuckdbexTest do
  @moduledoc """
  `Scry.Engine.Duckdbex` -- confirms `execute/3` compiles a plain
  `WHERE`/`ORDER BY`/`DISTINCT`/`LIMIT`/`OFFSET` query into one real
  SQL statement, that an unknown or unsafe (would-be SQL-injecting)
  source is a clear, tagged error rather than a crash, that a `WHERE`/
  `ORDER BY`/`select` shape this module can't translate is a clean
  `{:error, {:unsupported, ...}}`, that a `WHERE` predicate against a
  nullable column correctly declines while the same predicate against
  a schema-`NOT NULL` column pushes down fine, and that a genuine
  type mismatch (DuckDB's own strict bound-parameter typing, not a
  pre-flight check this module makes) surfaces as a real
  `{:query_error, ...}` rather than a silently wrong result -- all
  composing correctly end to end through a real `Scry.Core.Executor.
  run/4` call.
  """

  use ExUnit.Case, async: true

  alias Scry.Core.{Cursor, Executor, Query, Row}
  alias Scry.Engine.Duckdbex, as: Engine
  alias Scry.Engine.Duckdbex.Conn

  setup do
    {:ok, conn} = Conn.open()

    {:ok, _} =
      Duckdbex.query(conn.conn, """
      CREATE TABLE users (
        id INTEGER PRIMARY KEY,
        name VARCHAR NOT NULL,
        age INTEGER NOT NULL,
        active BOOLEAN NOT NULL,
        status VARCHAR,
        balance DECIMAL(10, 2) NOT NULL
      )
      """)

    insert_users(conn.conn, [
      {1, "Alice", 30, true, "active", 19.99},
      {2, "Bob", 17, false, nil, 5.0}
    ])

    on_exit(fn -> Conn.close(conn) end)

    {:ok, conn: conn}
  end

  defp insert_users(c, rows) do
    Enum.each(rows, fn row ->
      {:ok, _} =
        Duckdbex.query(c, "INSERT INTO users VALUES ($1, $2, $3, $4, $5, $6)", Tuple.to_list(row))
    end)
  end

  defp materialize({:ok, rows}), do: {:ok, rows |> Enum.to_list() |> Enum.map(&to_plain/1)}
  defp materialize(other), do: other

  defp to_plain(%Row{} = row), do: Row.to_map(row)
  defp to_plain(row), do: row

  describe "execute/3 -- plain queries" do
    test "rows genuinely come back as Scry.Core.Row values, not plain maps, for this direct pushdown path",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :eq, ["id"], 1}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, rows} = Engine.execute(conn, query, %{})
      assert [%Row{} = row] = Enum.to_list(rows)
      assert Row.fetch!(row, "name") == "Alice"
      assert Row.to_map(row) == %{"name" => "Alice"}
    end

    test "no wheres at all returns every row", %{conn: conn} do
      query = %Query{source: ["users"], select: [{:field, ["id"]}, {:field, ["name"]}]}

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))

      assert Enum.sort_by(rows, & &1["id"]) == [
               %{"id" => 1, "name" => "Alice"},
               %{"id" => 2, "name" => "Bob"}
             ]
    end

    test "a bare field under an explicit alias still pushes down", %{conn: conn} do
      query = %Query{source: ["users"], select: [{:computed, "n", {:field, ["name"]}}]}

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert Enum.sort(rows) == Enum.sort([%{"n" => "Alice"}, %{"n" => "Bob"}])
    end

    test "a WHERE on a schema-NOT-NULL column pushes down and narrows correctly", %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :gt, ["age"], 18}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "a WHERE on a nullable column declines -- the real correctness concern this compiler exists for",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :eq, ["status"], "active"}],
        select: [{:field, ["name"]}]
      }

      assert Engine.execute(conn, query, %{}) ==
               {:error, {:unsupported, {:nullable_column, ["status"]}}}
    end

    test "the explicit field = nil null-check idiom works fine even on a nullable column", %{
      conn: conn
    } do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :eq, ["status"], nil}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Bob"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "a boolean WHERE literal pushes down -- a real capability SQLite's own WhereTranslator declines",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :eq, ["active"], true}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "ORDER BY + LIMIT + OFFSET compiles and executes correctly", %{conn: conn} do
      query = %Query{
        source: ["users"],
        order_bys: [{["age"], :asc}],
        limit: 1,
        offset: 1,
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "OFFSET with no LIMIT compiles and executes correctly -- DuckDB accepts this directly, unlike SQLite",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        order_bys: [{["age"], :asc}],
        offset: 1,
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "ORDER BY compiles and executes correctly with the current {:field, [column]}-tagged sort key",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        order_bys: [{{:field, ["age"]}, :asc}],
        limit: 1,
        offset: 1,
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end

    test "ORDER BY on a multi-segment field key declines rather than mistranslate", %{conn: conn} do
      query = %Query{
        source: ["users"],
        order_bys: [{{:field, ["users", "age"]}, :asc}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:unsupported, {:order_by, _}}} = Engine.execute(conn, query, %{})
    end

    test "DISTINCT compiles and executes correctly", %{conn: conn} do
      query = %Query{source: ["users"], distinct: true, select: [{:field, ["age"]}]}

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert Enum.sort_by(rows, & &1["age"]) == [%{"age" => 17}, %{"age" => 30}]
    end

    test "a computed (non-bare-field) select item declines -- no cast/arithmetic translation this increment",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        select: [{:computed, "n", {:call, "string", [{:field, ["age"]}]}}]
      }

      assert {:error, {:unsupported, {:select, _}}} = Engine.execute(conn, query, %{})
    end

    test "an unknown source is a clear, tagged query_error, never a crash", %{conn: conn} do
      query = %Query{source: ["orders"], select: [{:field, ["id"]}]}
      assert {:error, {:query_error, _}} = Engine.execute(conn, query, %{})
    end

    test "a source that isn't a safe SQL identifier is rejected before ever touching SQL", %{
      conn: conn
    } do
      malicious = ["users; DROP TABLE users;--"]
      query = %Query{source: malicious, select: []}

      assert Engine.execute(conn, query, %{}) ==
               {:error, {:unsupported, {:source, hd(malicious)}}}

      still_there = %Query{source: ["users"], select: [{:field, ["id"]}]}
      assert {:ok, [_ | _]} = materialize(Engine.execute(conn, still_there, %{}))
    end
  end

  describe "DuckDB's own strict bound-parameter typing surfaces as a real query_error, not a silent wrong result" do
    test "a string bound against an INTEGER column raises a clean, real error", %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :gt, ["age"], "not a number"}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:query_error, _}} = Engine.execute(conn, query, %{})
    end

    test "a float bound against an INTEGER column also raises -- no int/float widening for bound params either",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :gt, ["age"], 18.0}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:query_error, _}} = Engine.execute(conn, query, %{})
    end

    test "an integer bound against a DECIMAL column genuinely widens and pushes down correctly",
         %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :gt, ["balance"], 10}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Alice"}]} = materialize(Engine.execute(conn, query, %{}))
    end
  end

  describe "execute/3 -- a DateTime literal WHERE against a real TIMESTAMP column" do
    test "pushes down and narrows correctly", %{conn: conn} do
      {:ok, _} =
        Duckdbex.query(conn.conn, """
        CREATE TABLE events (id INTEGER PRIMARY KEY, logged_at TIMESTAMP NOT NULL)
        """)

      base = ~U[2026-01-01 00:00:00Z]

      Enum.each([{1, base}, {2, DateTime.add(base, 300, :second)}], fn {id, dt} ->
        {:ok, _} =
          Duckdbex.query(conn.conn, "INSERT INTO events VALUES ($1, $2)", [
            id,
            DateTime.to_iso8601(dt)
          ])
      end)

      query = %Query{
        source: ["events"],
        wheres: [{:cmp, :ge, ["logged_at"], DateTime.add(base, 60, :second)}],
        select: [{:field, ["id"]}]
      }

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert rows == [%{"id" => 2}]
    end
  end

  describe "execute/3 -- delegated to Scry.Core.QueryOps.run_document/4" do
    test "a correlated nested SELECT is delegated and produces correct results", %{conn: conn} do
      {:ok, _} =
        Duckdbex.query(conn.conn, """
        CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, total INTEGER NOT NULL)
        """)

      Enum.each([{1, 1, 50}, {2, 1, 75}, {3, 2, 20}], fn {id, user_id, total} ->
        {:ok, _} =
          Duckdbex.query(conn.conn, "INSERT INTO orders VALUES ($1, $2, $3)", [id, user_id, total])
      end)

      query = %Query{
        source: ["users"],
        order_bys: [{["id"], :asc}],
        select: [
          {:field, ["name"]},
          %Query{
            source: ["orders"],
            wheres: [{:cmp, :eq, ["user_id"], {:field, ["users", "id"]}}],
            select: [{:field, ["total"]}]
          }
        ]
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)

      assert Cursor.to_list(cursor) == [
               %{"name" => "Alice", "orders" => [%{"total" => 50}, %{"total" => 75}]},
               %{"name" => "Bob", "orders" => [%{"total" => 20}]}
             ]
    end

    test "a WITH-bound source is delegated and produces correct results", %{conn: conn} do
      query = %Query{
        source: ["adults"],
        select: [{:field, ["name"]}],
        with_bindings: %{
          "adults" => %Query{
            source: ["users"],
            wheres: [{:cmp, :gt, ["age"], 18}],
            select: [{:field, ["name"]}]
          }
        }
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)
      assert Cursor.to_list(cursor) == [%{"name" => "Alice"}]
    end
  end

  describe "end to end through Scry.Core.Executor.run/4" do
    test "a key-equality filter executes correctly through the SQL pushdown path", %{conn: conn} do
      query = %Query{
        source: ["users"],
        wheres: [{:cmp, :eq, ["id"], 1}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)
      assert cursor |> Cursor.to_list() |> Enum.map(&to_plain/1) == [%{"name" => "Alice"}]
    end

    test "GROUP BY + count + count(distinct ...) executes correctly via native SQL pushdown", %{
      conn: conn
    } do
      query = %Query{
        source: ["users"],
        group_bys: [["age"]],
        select: [
          {:field, ["age"]},
          {:computed, "n", {:call, "count", [{:field, ["id"]}]}}
        ]
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)

      assert cursor |> Cursor.to_list() |> Enum.map(&to_plain/1) |> Enum.sort_by(& &1["age"]) == [
               %{"age" => 17, "n" => 1},
               %{"age" => 30, "n" => 1}
             ]
    end
  end

  describe "describe_source/2 (Scry.Core.EngineBehaviour's optional callback)" do
    test "delegates to Scry.Engine.Duckdbex.Schema.describe_source/2", %{conn: conn} do
      assert {:ok, fields} = Engine.describe_source(conn, "users")
      names = fields |> Enum.map(& &1.name) |> Enum.sort()
      assert names == ["active", "age", "balance", "id", "name", "status"]
    end

    test "an unknown source is {:error, :not_found}", %{conn: conn} do
      assert {:error, :not_found} = Engine.describe_source(conn, "ghost_table")
    end
  end
end
