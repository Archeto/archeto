defmodule ArchetoCli.Scripts.ReleaseShimTest do
  @moduledoc """
  The release's `bin/wardmast` shim (rel/overlays/bin/wardmast, docs/rename/archeto.md R2):
  it execs `bin/archeto` beside it, rewriting the old module namespace in an `eval` or
  `rpc` expression. The shim and this test name the old identifiers on purpose, so
  scripts/rename/rules.tsv excludes both from the rename.
  """
  use ExUnit.Case, async: true

  import Bitwise

  @rel Path.expand("../../../../rel", __DIR__)

  @moduletag :tmp_dir

  # A stand-in for the release's real start script: one argument per line,
  # so a test sees exactly the argv the shim exec'd it with.
  defp fake_release_bin!(dir) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    shim = Path.join(bin, "wardmast")
    File.cp!(Path.join(@rel, "overlays/bin/wardmast"), shim)
    File.chmod!(shim, 0o755)

    File.write!(
      Path.join(bin, "archeto"),
      "#!/bin/sh\nfor a in \"$@\"; do echo \"[$a]\"; done\n"
    )

    File.chmod!(Path.join(bin, "archeto"), 0o755)
    shim
  end

  test "is executable and execs bin/archeto beside it with the same arguments", %{
    tmp_dir: dir
  } do
    assert (File.stat!(Path.join(@rel, "overlays/bin/wardmast")).mode &&& 0o111) != 0
    shim = fake_release_bin!(dir)

    assert {"[start]\n[--foo]\n[a b]\n", 0} = System.cmd(shim, ["start", "--foo", "a b"])
    assert {"", 0} = System.cmd(shim, [])
  end

  test "rewrites the old module namespace in an eval or rpc expression", %{tmp_dir: dir} do
    shim = fake_release_bin!(dir)

    assert {"[eval]\n[Archeto.Release.migrate()]\n", 0} =
             System.cmd(shim, ["eval", "Wardmast.Release.migrate()"])

    assert {"[eval]\n[Archeto.Release.rollback(Archeto.Repo, 20260101000000)]\n", 0} =
             System.cmd(shim, [
               "eval",
               "Wardmast.Release.rollback(Wardmast.Repo, 20260101000000)"
             ])

    assert {"[rpc]\n[ArchetoWeb.Endpoint.config(:url)]\n", 0} =
             System.cmd(shim, ["rpc", "WardmastWeb.Endpoint.config(:url)"])

    assert {"[eval]\n[:\"Elixir.Archeto.Release\".migrate()]\n[extra arg]\n", 0} =
             System.cmd(shim, ["eval", ~s|:"Elixir.Wardmast.Release".migrate()|, "extra arg"])

    multi = "x = Wardmast.Release.Backup\nx.eval_from_env()"

    assert {"[eval]\n[x = Archeto.Release.Backup\nx.eval_from_env()]\n", 0} =
             System.cmd(shim, ["eval", multi])
  end

  test "leaves everything else alone", %{tmp_dir: dir} do
    shim = fake_release_bin!(dir)

    # Not a module of ours, a word in a string, an arg that is not the expression.
    expr = ~s|IO.puts({MyWardmast.Thing, Foo.Wardmast.Bar, "Wardmast rocks"})|

    assert {"[eval]\n[#{expr}]\n", 0} == System.cmd(shim, ["eval", expr])

    assert {"[start]\n[Wardmast.Release]\n", 0} =
             System.cmd(shim, ["start", "Wardmast.Release"])
  end

  test "follows a symlink to itself back to the release's bin/", %{tmp_dir: dir} do
    shim = fake_release_bin!(dir)
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.ln_s!(shim, Path.join(elsewhere, "wardmast"))

    assert {"[version]\n", 0} = System.cmd(Path.join(elsewhere, "wardmast"), ["version"])
  end

  test "says so when bin/archeto is missing", %{tmp_dir: dir} do
    shim = fake_release_bin!(dir)
    File.rm!(Path.join(dir, "bin/archeto"))

    assert {out, 127} = System.cmd(shim, ["start"], stderr_to_stdout: true)
    assert out =~ "bin/archeto"
  end
end
