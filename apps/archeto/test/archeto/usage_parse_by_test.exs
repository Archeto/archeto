defmodule Archeto.UsageParseByTest do
  # Parses raw strings only, so it holds whatever ran before it: calling
  # `parse_by/1` is itself what loads `Archeto.Usage` and its atoms.
  use ExUnit.Case, async: true

  alias Archeto.Usage

  test "parses the deprecated aliases from raw strings, un-normalized" do
    assert Usage.parse_by("campaign") == {:ok, :campaign}
    assert Usage.parse_by("account") == {:ok, :account}
  end

  test "parses every acceptable grouping" do
    for by <- Usage.acceptable_groupings() do
      assert Usage.parse_by(Atom.to_string(by)) == {:ok, by}
    end
  end

  test "rejects anything else, including existing atoms and non-strings" do
    assert Usage.parse_by("ok") == :error
    assert Usage.parse_by("no-such-grouping-#{System.unique_integer([:positive])}") == :error
    assert Usage.parse_by("") == :error
    assert Usage.parse_by(nil) == :error
    assert Usage.parse_by(:epic) == :error
  end
end
