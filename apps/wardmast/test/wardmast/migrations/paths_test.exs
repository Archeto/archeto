defmodule Wardmast.Migrations.PathsTest do
  @moduledoc """
  The per-adapter migration paths and the freeze/ordering rules that keep the
  three directories coherent (bd-6qgvtd, `docs/database-migrations.md`).
  """
  use ExUnit.Case, async: true

  alias Wardmast.Migrations.Paths

  defp versions(dir) do
    dir
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.map(fn file ->
      [version | _] = file |> Path.basename() |> String.split("_", parts: 2)
      {String.to_integer(version), file}
    end)
  end

  test "SQLite runs [legacy, common], Postgres [postgres baseline, common]" do
    assert [legacy, common] = Paths.for_flavour(:sqlite)
    assert String.ends_with?(legacy, "priv/repo/migrations")
    assert String.ends_with?(common, "priv/repo/migrations_common")

    assert [baseline, ^common] = Paths.for_flavour(:postgres)
    assert String.ends_with?(baseline, "priv/repo/migrations_postgres")
  end

  test "current/0 is the build flavour's paths, all existing directories" do
    assert Paths.current() == Paths.for_flavour(Wardmast.Repo.adapter_flavour())
    assert Enum.all?(Paths.current(), &File.dir?/1)
  end

  test "mix-relative paths mirror the absolute ones" do
    assert Paths.relative(:sqlite) == ["priv/repo/migrations", "priv/repo/migrations_common"]

    assert Paths.relative(:postgres) == [
             "priv/repo/migrations_postgres",
             "priv/repo/migrations_common"
           ]
  end

  test "mix.exs hands the Ecto tasks the same directories" do
    mix_exs = File.read!(Path.expand("../../../mix.exs", __DIR__))

    for flavour <- [:sqlite, :postgres], path <- Paths.relative(flavour) do
      assert mix_exs =~ ~s("#{path}"), "mix.exs does not name #{path}"
    end
  end

  test "the legacy SQLite directory is frozen at the baseline version" do
    head = Paths.baseline_version()
    legacy = versions(Paths.legacy())

    assert legacy != []

    late = for {v, file} <- legacy, v > head, do: Path.basename(file)

    assert late == [],
           "priv/repo/migrations is frozen at #{head}; move #{inspect(late)} to " <>
             "priv/repo/migrations_common (docs/database-migrations.md)"

    assert legacy |> Enum.map(&elem(&1, 0)) |> Enum.max() == head,
           "the newest legacy migration must be the baseline version #{head}"
  end

  test "the Postgres baseline is one file at the baseline version" do
    assert [{version, _file}] = versions(Paths.postgres_baseline())
    assert version == Paths.baseline_version()
  end

  test "every common migration sorts after the baseline and versions are unique" do
    head = Paths.baseline_version()
    common = versions(Paths.common())

    early = for {v, file} <- common, v <= head, do: Path.basename(file)
    assert early == [], "migrations_common versions must be > #{head}: #{inspect(early)}"

    all = Enum.flat_map([Paths.legacy(), Paths.common()], &versions/1)
    assert length(all) == all |> Enum.uniq_by(&elem(&1, 0)) |> length()
  end
end
