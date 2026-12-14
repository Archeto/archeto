defmodule Wardmast.Tasks.Issue.Changes.GenerateIdTest do
  use ExUnit.Case, async: true

  alias Wardmast.Tasks.Issue.Changes.GenerateId

  test "retries when the generated id already exists" do
    {:ok, seq} = Agent.start_link(fn -> ["aaaaaa", "aaaaaa", "bbbbbb"] end)
    gen = fn -> Agent.get_and_update(seq, fn [h | t] -> {h, t} end) end

    assert GenerateId.unique_id("bd", &(&1 == "bd-aaaaaa"), gen) == "bd-bbbbbb"
  end

  test "retries when the id was just issued in this process (same bulk batch)" do
    {:ok, seq} = Agent.start_link(fn -> ["cccccc", "cccccc", "dddddd"] end)
    gen = fn -> Agent.get_and_update(seq, fn [h | t] -> {h, t} end) end

    assert GenerateId.unique_id("bd", fn _ -> false end, gen) == "bd-cccccc"
    assert GenerateId.unique_id("bd", fn _ -> false end, gen) == "bd-dddddd"
  end

  test "raises after exhausting attempts" do
    assert_raise RuntimeError, ~r/unique issue id/, fn ->
      GenerateId.unique_id("bd", fn _ -> true end, fn -> "zzzzzz" end)
    end
  end
end
