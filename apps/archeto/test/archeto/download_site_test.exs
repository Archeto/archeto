defmodule Archeto.DownloadSiteTest do
  @moduledoc """
  The static download page under `site/` (bd-5ah3s8): generated from the
  release's asset list, product name only in `site/site.json`, unsigned-dmg
  note driven by the asset name, Pages workflow skips prereleases.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @site Path.join(@root, "site")

  Code.require_file(Path.join(@site, "lib/site_build.ex"))

  setup_all do
    %{
      config: SiteBuild.load_config(Path.join(@site, "site.json")),
      release: @site |> Path.join("test/fixtures/v0.6.61.json") |> File.read!() |> JSON.decode!(),
      template: @site |> Path.join("index.html.tmpl") |> File.read!()
    }
  end

  defp html!(config, release, template) do
    assert {:ok, html} = SiteBuild.render(config, release, template)
    html
  end

  test "links point at the release's own assets, no per-release edits", c do
    html = html!(c.config, c.release, c.template)
    base = "https://github.com/Archeto/archeto/releases/download/v0.6.61/"

    for name <- [
          "Archeto-0.6.61-macos-arm64-unsigned.dmg",
          "Archeto-0.6.61-macos-x86_64-unsigned.dmg",
          "Archeto-0.6.61-linux-x86_64.AppImage",
          "Archeto-0.6.61-linux-x86_64.deb",
          "Archeto-0.6.61-linux-x86_64.rpm"
        ] do
      assert html =~ ~s(href="#{base}#{name}")
      refute html =~ "Wardmast-0.6.61"
    end

    assert html =~
             "curl -fsSL https://github.com/Archeto/archeto/releases/latest/download/install.sh | sh"

    assert html =~ "brew install --cask archeto/tap/archeto-desktop"
    assert html =~ "brew install archeto/tap/archeto"
    assert html =~ "releases/tag/v0.6.61"
    refute html =~ "api.github.com"
  end

  test "the committed site config publishes on archeto.dev from the Archeto/archeto repo", c do
    assert c.config["cname"] == "archeto.dev"
    assert c.config["repo"] == "Archeto/archeto"
    assert c.config["product_name"] == "Archeto"
    assert c.config["cli_name"] == "archeto"
    assert c.config["brew_tap"] == "archeto/tap"

    out = Path.join(System.tmp_dir!(), "site-cname-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(out) end)
    rel = Path.join(@site, "test/fixtures/v0.6.61.json")

    assert :ok = SiteBuild.build(Path.join(@site, "site.json"), rel, out)
    assert File.read!(Path.join(out, "CNAME")) == "archeto.dev\n"
    refute File.read!(Path.join(out, "index.html")) =~ "wardmast.dev"
  end

  test "unsigned note appears only when a dmg name contains unsigned", c do
    assert html!(c.config, c.release, c.template) =~ ~s(id="unsigned-note")

    signed =
      Map.update!(c.release, "assets", fn assets ->
        Enum.map(assets, &%{&1 | "name" => String.replace(&1["name"], "-unsigned", "")})
      end)

    html = html!(c.config, signed, c.template)
    refute html =~ ~s(id="unsigned-note")
    assert html =~ "Archeto-0.6.61-macos-arm64.dmg"
  end

  test "drafts and prereleases are skipped", c do
    for r <- [
          %{c.release | "isPrerelease" => true},
          %{c.release | "isDraft" => true},
          %{c.release | "tagName" => "v1.0.0-rc1"}
        ] do
      assert {:skip, _} = SiteBuild.render(c.config, r, c.template)
    end
  end

  test "name and slug come from site.json; CNAME written only when set", c do
    assert html!(%{c.config | "product_name" => "Renamed"}, c.release, c.template) =~
             "<title>Download Renamed 0.6.61</title>"

    out = Path.join(System.tmp_dir!(), "site-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(out) end)
    cfg = Path.join(out, "cfg")
    File.mkdir_p!(cfg)
    File.cp_r!(@site, cfg <> "/site")
    cfg_path = Path.join(cfg, "site/site.json")
    rel = Path.join(@site, "test/fixtures/v0.6.61.json")

    File.write!(cfg_path, JSON.encode!(%{c.config | "cname" => ""}))
    assert :ok = SiteBuild.build(cfg_path, rel, Path.join(out, "a"))
    refute File.exists?(Path.join(out, "a/CNAME"))

    File.write!(cfg_path, JSON.encode!(%{c.config | "cname" => "get.example.org"}))
    assert :ok = SiteBuild.build(cfg_path, rel, Path.join(out, "b"))
    assert File.read!(Path.join(out, "b/CNAME")) == "get.example.org\n"
  end

  test "product name is not hard-coded in the page source" do
    files =
      Enum.flat_map(
        ~w(index.html.tmpl marketing.html.tmpl build.exs assets/*.css assets/*.js lib/*),
        &Path.wildcard(Path.join(@site, &1))
      )

    assert files != []

    for f <- files do
      refute File.read!(f) =~ ~r/wardmast/i, "#{f} hard-codes the product name"
    end
  end

  test "pages workflow deploys on published non-prerelease, dispatch and call" do
    raw = File.read!(Path.join(@root, ".github/workflows/pages.yml"))
    {:ok, wf} = YamlElixir.read_from_string(raw)
    on = wf["on"] || wf[true]
    assert Map.has_key?(on, "release") and Map.has_key?(on, "workflow_dispatch")
    assert Map.has_key?(on, "workflow_call")
    assert on["release"]["types"] == ["published"]
    assert raw =~ "actions/deploy-pages"
    assert raw =~ "actions/upload-pages-artifact"
    assert raw =~ "github.event.release.prerelease"
    assert raw =~ "github.event.release.draft"

    {:ok, rel} =
      YamlElixir.read_from_string(File.read!(Path.join(@root, ".github/workflows/release.yml")))

    assert rel["jobs"]["pages"]["uses"] == "./.github/workflows/pages.yml"

    for job <- ~w(build desktop-linux sign-and-attest homebrew) do
      assert job in List.wrap(rel["jobs"]["pages"]["needs"])
    end
  end
end
