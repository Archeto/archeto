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

  The check runs the script as a bare perl would: any module other than
  `strict` and `warnings` fails to load. Fedora's `perl-interpreter` brings
  those two (from `perl-libs`) but not `FindBin`, `Getopt::Long`, `File::Path`
  or `File::Basename`, which are separate packages there, so a script that
  needs one breaks on such a host while it passes on one that happens to have
  it (CI's Ubuntu).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # perl -e: refuse every module but strict and warnings, then run the script
  # named by the first argument with the rest. rename.pl ends in exit(0 | 1);
  # reaching the end of this means it did not run.
  @bare_perl ~S"""
  BEGIN {
    unshift @INC, sub {
      my (undef, $file) = @_;
      return if $file eq 'strict.pm' || $file eq 'warnings.pm';
      die "$file is not in a bare perl (Fedora's perl-interpreter)\n";
    };
  }
  $0 = shift @ARGV;
  do $0;
  print STDERR $@ || "cannot read $0: $!\n";
  exit 3;
  """

  # The files that use the marker, and why.
  @marker_allowlist %{
    "README.md" =>
      "functional old names (legacy env vars, unit and env-file fallbacks) are kept on purpose",
    "docs/user/backup-and-key-recovery.md" =>
      "the Linux desktop app's data home (~/.wardmast) is functional",
    "docs/user/install.md" =>
      "the old tap name (wardmast/tap) is functional: its tap_migrations.json forwards the cask",
    "apps/archeto/test/archeto/legacy_module_name_test.exs" =>
      "a legacy-looking name that is not a namespace must stay as written",
    "apps/archeto_cli/test/archeto_cli/cmd/self_update_test.exs" =>
      "the test drives the pre-R3 legacy command name through self-update on purpose",
    "docs/release-process.md" =>
      "the signed-asset list names the deprecated ward shim asset the release still ships"
  }

  # Where the marker is defined or documented rather than used.
  @marker_docs [
    "scripts/rename/",
    "docs/rename/",
    "apps/archeto/test/archeto/rename_guard_test.exs",
    "apps/archeto/test/archeto/surface_guard_test.exs"
  ]

  test "nothing is left to rename outside the documented exclusions" do
    {out, status} =
      System.cmd("perl", ["-e", @bare_perl, "./scripts/rename/rename.pl", "--check"],
        cd: @root,
        env: [{"PERL5LIB", nil}, {"PERL5OPT", nil}],
        stderr_to_stdout: true
      )

    assert status != 1, """
    scripts/rename/rename.pl --check found old identifiers to rename. Run
    scripts/rename/rehearse.sh, or, for a line that must keep the old name, add a
    `rename:keep` marker and put its file on this test's allowlist:

    #{out}
    """

    assert status == 0, """
    scripts/rename/rename.pl --check did not run on a bare perl (exit #{status}).
    It may load strict and warnings and nothing else:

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
