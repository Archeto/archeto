defmodule Wardmast.Migrations.LintTest do
  @moduledoc """
  The portable-DSL lint for `priv/repo/migrations_common/` (bd-6qgvtd): raw SQL
  there needs an adapter branch. The fixtures prove it fires; the last test
  runs it over the real directory, which is the CI gate.
  """
  use ExUnit.Case, async: true

  alias Wardmast.Migrations.{Lint, Paths}

  @fixtures Path.expand("../../fixtures/migration_lint", __DIR__)

  defp violations(name), do: Lint.check_file(Path.join(@fixtures, name))
  defp calls(name), do: name |> violations() |> Enum.map(& &1.call)

  test "portable Ecto DSL passes" do
    assert violations("portable.exs") == []
  end

  test "a bare execute/1 fires, with its line" do
    assert [%{call: "execute", line: 5, file: file}, %{call: "execute", line: 8}] =
             violations("raw_execute.exs")

    assert String.ends_with?(file, "raw_execute.exs")
  end

  test "repo().query!, Ecto.Adapters.SQL and fragment/1 fire" do
    assert Enum.sort(calls("raw_query_and_fragment.exs")) ==
             ["Ecto.Adapters.SQL.query!", "fragment", "query!"]
  end

  test "raw SQL under an adapter branch passes" do
    assert violations("adapter_branched.exs") == []
  end

  test "the branch covers only its own body" do
    assert [%{call: "execute", line: 10}] = violations("branched_but_leaks.exs")
  end

  test "check_dir/1 reports every file's violations, sorted" do
    files = @fixtures |> Lint.check_dir() |> Enum.map(&Path.basename(&1.file)) |> Enum.uniq()

    assert files == ["branched_but_leaks.exs", "raw_execute.exs", "raw_query_and_fragment.exs"]
  end

  test "format/1 names the file, line and the way out" do
    text = @fixtures |> Path.join("raw_execute.exs") |> Lint.check_file() |> Lint.format()

    assert text =~ "raw_execute.exs:5"
    assert text =~ "execute"
    assert text =~ "adapter_flavour"
  end

  test "priv/repo/migrations_common holds no raw SQL outside an adapter branch" do
    assert Lint.check_dir(Paths.common()) == [], Lint.format(Lint.check_dir(Paths.common()))
  end
end
