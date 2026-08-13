defmodule Scry.Engine.Duckdbex.WhereTranslatorPropertyTest do
  @moduledoc """
  Property coverage for the one genuinely new piece of machinery this
  package's own `WhereTranslator` needed beyond a straight port of
  `scry_engine_exqlite`'s own module: DuckDB's `$1, $2, ...` named
  placeholders (unlike SQLite's positional `?`) mean every recursive
  helper has to thread a running counter through the whole predicate
  tree so each bound value gets a globally correct, sequential number
  -- exactly the kind of "must hold for every input, not just the
  ones a hand-written example happens to cover" invariant AGENTS.md
  calls for a property test over.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Scry.Engine.Duckdbex.WhereTranslator

  # A real Scry field is always a valid SQL identifier (letters/underscore
  # first, then alphanumeric/underscore) -- `string(:alphanumeric, ...)`
  # alone can generate a digit-leading string like "0", which is
  # correctly *not* a valid identifier and would make `identifier?/1`
  # (rightly) decline it, not a translation bug to chase.
  defp field_gen do
    StreamData.bind(
      {StreamData.string(?a..?z, length: 1), StreamData.string(:alphanumeric, max_length: 5)},
      fn {first, rest} -> StreamData.constant(first <> rest) end
    )
  end

  defp value_gen,
    do: StreamData.one_of([StreamData.integer(), StreamData.string(:alphanumeric, max_length: 6)])

  defp cmp_gen do
    StreamData.bind({field_gen(), value_gen()}, fn {field, value} ->
      StreamData.constant({:cmp, :eq, [field], value})
    end)
  end

  defp placeholder_numbers(sql) do
    ~r/\$(\d+)/
    |> Regex.scan(sql)
    |> Enum.map(fn [_whole, digits] -> String.to_integer(digits) end)
  end

  property "a flat list of :cmp predicates numbers every placeholder sequentially, one per bound value" do
    check all(predicates <- StreamData.list_of(cmp_gen(), min_length: 1, max_length: 10)) do
      assert {:ok, sql, bind_params} = WhereTranslator.translate(predicates, %{})

      assert length(bind_params) == length(predicates)
      assert placeholder_numbers(sql) == Enum.to_list(1..length(predicates))
    end
  end

  property "a nested AND/OR/NOT tree still numbers every placeholder sequentially, left to right" do
    check all(cmps <- StreamData.list_of(cmp_gen(), min_length: 2, max_length: 8)) do
      tree = Enum.reduce(tl(cmps), hd(cmps), fn cmp, acc -> {:and, acc, {:not, cmp}} end)

      assert {:ok, sql, bind_params} = WhereTranslator.translate([tree], %{})

      assert length(bind_params) == length(cmps)
      assert placeholder_numbers(sql) == Enum.to_list(1..length(cmps))
    end
  end

  property "an IN list allocates one consecutive placeholder per value, in order" do
    check all(
            field <- field_gen(),
            values <- StreamData.list_of(value_gen(), min_length: 1, max_length: 10)
          ) do
      assert {:ok, sql, bind_params} = WhereTranslator.translate([{:in, [field], values}], %{})

      assert bind_params == values
      assert placeholder_numbers(sql) == Enum.to_list(1..length(values))
    end
  end
end
