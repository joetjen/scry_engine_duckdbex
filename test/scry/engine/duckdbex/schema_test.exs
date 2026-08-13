defmodule Scry.Engine.Duckdbex.SchemaTest do
  use ExUnit.Case, async: true

  alias Scry.Engine.Duckdbex.{Conn, Schema}

  setup do
    {:ok, conn} = Conn.open()

    {:ok, _} =
      Duckdbex.query(conn.conn, """
      CREATE TABLE t (
        id INTEGER NOT NULL,
        name VARCHAR NOT NULL,
        nickname VARCHAR
      )
      """)

    on_exit(fn -> Conn.close(conn) end)
    {:ok, conn: conn}
  end

  describe "table_info/2" do
    test "notnull/pk come back as real booleans, not 0/1 integers", %{conn: conn} do
      assert {:ok, rows} = Schema.table_info(conn, "t")
      assert [[0, "id", "INTEGER", true, nil, false] | _] = normalize(rows)
    end

    test "a genuinely unknown table is a real query_error, not an empty result", %{conn: conn} do
      assert {:error, {:query_error, _}} = Schema.table_info(conn, "ghost")
    end
  end

  defp normalize(rows) do
    Enum.map(rows, fn [cid, name, type, notnull, dflt, pk] ->
      [cid, to_string(name), type, notnull, dflt, pk]
    end)
  end

  describe "verify/3" do
    test "every not_null_columns entry schema-guaranteed NOT NULL is :ok", %{conn: conn} do
      assert Schema.verify(conn, "t", ["id", "name"]) == :ok
    end

    test "a nullable column among not_null_columns declines", %{conn: conn} do
      assert Schema.verify(conn, "t", ["nickname"]) ==
               {:error, {:unsupported, {:nullable_column, ["nickname"]}}}
    end

    test "an empty not_null_columns list is always :ok, even for an unknown table", %{conn: conn} do
      assert Schema.verify(conn, "ghost", []) == :ok
    end

    test "an unknown table proceeds (:ok), letting the real compiled query surface its own error",
         %{conn: conn} do
      assert Schema.verify(conn, "ghost", ["id"]) == :ok
    end
  end

  describe "describe_source/2" do
    test "converts real schema rows into introspected_field()s", %{conn: conn} do
      assert {:ok, fields} = Schema.describe_source(conn, "t")
      by_name = Map.new(fields, &{&1.name, &1})

      assert by_name["id"] == %{name: "id", nullable: false, scalar: :integer}
      assert by_name["name"] == %{name: "name", nullable: false, scalar: :string}
      assert by_name["nickname"] == %{name: "nickname", nullable: true, scalar: :string}
    end

    test "an unknown source is {:error, :not_found}", %{conn: conn} do
      assert Schema.describe_source(conn, "ghost") == {:error, :not_found}
    end

    test "a DECIMAL column reports :unknown, not :float -- its own row values don't come back as a native float",
         %{conn: conn} do
      {:ok, _} = Duckdbex.query(conn.conn, "CREATE TABLE money (amount DECIMAL(10,2))")
      assert {:ok, [field]} = Schema.describe_source(conn, "money")
      assert field.scalar == :unknown
    end

    test "a BOOLEAN column reports :boolean", %{conn: conn} do
      {:ok, _} = Duckdbex.query(conn.conn, "CREATE TABLE flags (active BOOLEAN)")
      assert {:ok, [field]} = Schema.describe_source(conn, "flags")
      assert field.scalar == :boolean
    end
  end
end
