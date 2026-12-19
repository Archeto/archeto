defmodule Archeto.DistributionGuardTest do
  @moduledoc """
  The distribution rename (ARC-R4, `docs/rename/archeto.md`) stays done: no file
  hard-codes the old repo, org, tap, registry namespace or `wardmast.dev` URL.

  Forbidden: the `Wardmast/wardmast` slug, `github.com/wardmast`, `ghcr.io/wardmast`,
  the `wardmast/homebrew-tap` and `wardmast/tap` taps, and any URL or host on
  `wardmast.dev` (that domain lapses on the operator's word, 2026-12-18: nothing may
  link to it, redirect from it or serve a CNAME for it). The k8s label *keys*
  `wardmast.dev/<name>` are names, not URLs, and are read-compatible by decision L7
  (`Archeto.NodeAgent.K8s.Labels`), so they are not matched.

  The legacy allowlist below is the complete list of places that must keep an old
  name on purpose: the shim-window publishers and readers, the migration material,
  and the rename plan itself. Test files are fixtures and are not scanned. Adding to
  the list needs a reason next to the entry.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  @forbidden [
    ~r{wardmast/wardmast(?![-\w]|\.\w)}i,
    ~r{github\.com/wardmast}i,
    ~r{ghcr\.io/wardmast}i,
    ~r{wardmast/homebrew-tap}i,
    ~r{wardmast/tap}i,
    ~r{://[^\s"'`)]*wardmast\.dev}i,
    ~r{[\w-]+\.wardmast\.dev}i,
    ~r{@wardmast\.dev}i
  ]

  # path prefix => reason
  @legacy_allowlist %{
    "docs/rename/" => "the rename plan: it records the old names",
    "scripts/rename/" => "the rename tool's rules name what they rewrite",
    "scripts/migrate-from-arbiter.sh" => "the Arbiter-era migration, frozen",
    "docs/migrate-from-arbiter.md" => "the Arbiter-era migration, frozen",
    "docs/migrate-to-archeto-cluster.md" =>
      "the cluster chart migration runbook: the old chart and image are what it moves from",
    ".github/workflows/release.yml" =>
      "publishes the legacy GHCR names and checks pre-transfer signatures (shim window)",
    "apps/archeto_cli/lib/archeto_cli/cmd/release_deploy/signature.ex" =>
      "releases signed before the transfer carry the pre-transfer repo identity",
    "scripts/install.sh" => "same: cosign identity of pre-transfer releases",
    "docs/release-process.md" =>
      "documents the legacy names, the old tap patch and the pre-transfer identity",
    "docs/user/install.md" => "tells users of the old tap how to move",
    "docs/remote-workers-k8s-runbook.md" =>
      "names the legacy chart/image pre-rename installs pull",
    "charts/archeto-node/README.md" =>
      "names the legacy chart/images and the pre-transfer identity",
    "packaging/homebrew/" => "the old tap's tap_migrations.json and its explanation",
    "apps/archeto/test/archeto/distribution_guard_test.exs" => "this file"
  }

  defp tracked_files do
    {out, 0} = System.cmd("git", ["ls-files", "-z"], cd: @root)

    out
    |> String.split("\0", trim: true)
    |> Enum.reject(&test_or_dep?/1)
    |> Enum.reject(&allowlisted?/1)
    |> Enum.filter(&File.regular?(Path.join(@root, &1)))
  end

  defp test_or_dep?(path),
    do:
      String.contains?(path, "/test/") or String.starts_with?(path, "deps/") or
        String.starts_with?(path, "test/") or
        Regex.match?(~r/\.(png|jpg|ico|icns|woff2?|gz|dmg)$/, path)

  defp allowlisted?(path),
    do: Enum.any?(Map.keys(@legacy_allowlist), &String.starts_with?(path, &1))

  test "no hard-coded Wardmast/wardmast, ghcr.io/wardmast, old tap or wardmast.dev URL outside the legacy allowlist" do
    hits =
      for path <- tracked_files(),
          content = File.read!(Path.join(@root, path)),
          String.valid?(content),
          {line, n} <- content |> String.split("\n") |> Enum.with_index(1),
          regex <- @forbidden,
          Regex.match?(regex, line) do
        "#{path}:#{n}: #{String.slice(line, 0, 140)}"
      end

    assert hits == [],
           "old distribution names outside the legacy allowlist (use Archeto/archeto, " <>
             "ghcr.io/archeto, archeto.dev, or allowlist the file with a reason):\n" <>
             Enum.join(Enum.uniq(hits), "\n")
  end

  test "the allowlist only names files or directories that exist" do
    for {path, _reason} <- @legacy_allowlist do
      assert File.exists?(Path.join(@root, path)), "#{path} is allowlisted but missing"
    end
  end

  test "the site config binds the download page to archeto.dev, not to wardmast.dev" do
    config = @root |> Path.join("site/site.json") |> File.read!() |> JSON.decode!()
    assert config["cname"] == "archeto.dev"
  end
end
