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

  # User-facing prose: the README, the user guide, every docs/*.md and the
  # download site. Left out on purpose: the migration docs (they name the old
  # footprint because that is their subject), docs/rename and docs/design
  # (historical records, and not under docs/*.md), the site's test fixtures
  # (they mirror real past releases) and docs/desktop-shell.md, which describes
  # the desktop shell's own data home, unit check and artifact names as the
  # shell code still spells them.
  @prose_excluded [
    "docs/migrate-to-archeto.md",
    "docs/migrate-from-arbiter.md",
    "docs/desktop-shell.md"
  ]

  @prose_banned [
    {~r/\bWardmast\b/, "capitalised \"Wardmast\" (write Archeto)"},
    {~r/\bArbiter\b/, "capitalised \"Arbiter\" (write Archeto)"},
    {~r{~/\.wardmast}, "`~/.wardmast` (a new install's data home is `~/.archeto`)"},
    {~r/wardmast\.service/, "`wardmast.service` (the unit is `archeto.service`)"},
    {~r/\b(formerly|renamed from|previously called)\b/i, "naming-history wording"}
  ]

  defp prose_files do
    docs =
      Path.wildcard(Path.join(@root, "docs/*.md")) ++
        Path.wildcard(Path.join(@root, "docs/user/**/*.md"))

    site =
      Path.join(@root, "site/**/*")
      |> Path.wildcard()
      |> Enum.reject(
        &(String.contains?(&1, ["/node_modules/", "/fixtures/", "/_build/", "/deps/"]) or
            File.dir?(&1))
      )
      |> Enum.filter(
        &(Path.extname(&1) in [
            ".md",
            ".html",
            ".tmpl",
            ".json",
            ".css",
            ".txt",
            ".ex",
            ".exs",
            ".js",
            ".svg"
          ])
      )

    [Path.join(@root, "README.md") | docs ++ site]
    |> Enum.reject(&(Path.relative_to(&1, @root) in @prose_excluded))
  end

  test "user-facing prose says Archeto and names the Archeto install footprint" do
    hits =
      for file <- prose_files(),
          {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          {re, why} <- @prose_banned,
          Regex.match?(re, line),
          do: "#{Path.relative_to(file, @root)}:#{n}: #{why}"

    assert hits == [], "Stale names in user-facing prose:\n" <> Enum.join(hits, "\n")
  end
end
