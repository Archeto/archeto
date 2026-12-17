defmodule Archeto.RenameGuardTest do
  @moduledoc """
  The internals rename (R2, `docs/rename/archeto.md`) stays done.

  `scripts/rename/rename.pl --check` (the engine `scripts/rename/rehearse.sh`
  drives) must find nothing left to rename. What it leaves alone is documented
  in `scripts/rename/rules.tsv`: the frozen-forever list and the other excluded
  files, existing migrations' module names, and every name the rules do not
  match (operator-visible names, prose, UI copy). A line that has to keep an old
  identifier on purpose carries a `rename:keep` marker, and only the files on
  the allowlist below may use one, so a new one is a reviewed decision.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # The files that use the marker, and why.
  @marker_allowlist %{
    "apps/archeto/test/archeto/legacy_module_name_test.exs" =>
      "a legacy-looking name that is not a namespace must stay as written"
  }

  # Where the marker is defined or documented rather than used.
  @marker_docs [
    "scripts/rename/",
    "docs/rename/",
    "apps/archeto/test/archeto/rename_guard_test.exs"
  ]

  test "nothing is left to rename outside the documented exclusions" do
    {out, status} =
      System.cmd("perl", ["scripts/rename/rename.pl", "--check"],
        cd: @root,
        stderr_to_stdout: true
      )

    assert status == 0, """
    scripts/rename/rename.pl --check found old identifiers to rename. Run
    scripts/rename/rehearse.sh, or, for a line that must keep the old name, add a
    `rename:keep` marker and put its file on this test's allowlist:

    #{out}
    """
  end

  test "only allowlisted files keep a line with a rename:keep marker" do
    {out, 0} = System.cmd("git", ["grep", "-l", "-e", "rename:keep"], cd: @root)

    users =
      out
      |> String.split("\n", trim: true)
      |> Enum.reject(fn path -> Enum.any?(@marker_docs, &String.starts_with?(path, &1)) end)
      |> Enum.sort()

    assert users == @marker_allowlist |> Map.keys() |> Enum.sort()
  end
end
