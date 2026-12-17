defmodule Archeto.SurfaceGuardTest do
  @moduledoc """
  The surface rename (R3, `docs/rename/archeto.md`) stays done.

  `scripts/rename/rename.pl --check --rules scripts/rename/surface.tsv` (the
  engine `scripts/rename/rehearse.sh --surface` drives) must find nothing left
  to rewrite: no `Wardmast` display string in UI copy, CLI help, docs or the
  README, no `ward <verb>` command line, and no "a Archeto" / "an Archeto"
  article slip. What the rules leave alone is documented in
  `scripts/rename/surface.tsv`: the legacy allowlist (migration and shim
  files, release plumbing that still carries the old name, the desktop shell's
  artifact names until R7, the tracker ownership markers and other strings
  that live in other people's repos) and any line with a `rename:keep` marker.

  A new `Wardmast` display string outside that allowlist fails this test; the
  fix is to write `Archeto`, or to add a rule or marker to `surface.tsv` with
  the reason. Like `Archeto.RenameGuardTest` it runs the script on a bare perl
  (only `strict` and `warnings`), so a host without the extra core modules
  still gets the check.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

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

  defp check(extra) do
    System.cmd(
      "perl",
      ["-e", @bare_perl, "./scripts/rename/rename.pl", "--check"] ++ extra,
      cd: @root,
      env: [{"PERL5LIB", nil}, {"PERL5OPT", nil}],
      stderr_to_stdout: true
    )
  end

  test "no Wardmast display string, ward command or a/an slip is left outside the legacy allowlist" do
    {out, status} = check(["--rules", "scripts/rename/surface.tsv"])

    assert status != 1, """
    scripts/rename/rename.pl --check --rules scripts/rename/surface.tsv found
    surface strings to rewrite. Write `Archeto` (and the `archeto` command), run
    scripts/rename/rehearse.sh --surface, or, for a line that must keep the old
    name, add a `rename:keep` marker with the reason:

    #{out}
    """

    assert status == 0, """
    the surface check did not run on a bare perl (exit #{status}):

    #{out}
    """
  end

  test "the surface table is the one the rehearsal script applies" do
    script = File.read!(Path.join(@root, "scripts/rename/rehearse.sh"))
    assert script =~ "--surface"
    assert script =~ "surface.tsv"
  end
end
