defmodule Archeto.MarketingSiteTest do
  @moduledoc """
  The static marketing front page under `site/` (bd-zx3aqw): `/` is the product
  page, `/download/` the generated download page. Pricing buttons and legal
  links come from `site/site.json`; null hides them.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @site Path.join(@root, "site")
  @release Path.join(@site, "test/fixtures/v0.6.61.json")

  Code.require_file(Path.join(@site, "lib/site_build.ex"))

  setup_all do
    %{config: SiteBuild.load_config(Path.join(@site, "site.json"))}
  end

  defp build!(config) do
    out = Path.join(System.tmp_dir!(), "site-mkt-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(out) end)
    cfg = Path.join(out, "cfg")
    File.mkdir_p!(cfg)
    File.cp_r!(@site, Path.join(cfg, "site"))
    path = Path.join(cfg, "site/site.json")
    File.write!(path, JSON.encode!(config))
    assert :ok = SiteBuild.build(path, @release, Path.join(out, "pub"))
    Path.join(out, "pub")
  end

  defp set(config) do
    config
    |> put_in(["pricing", "pro"], %{
      "checkout_url" => "https://buy.stripe.com/test_pro",
      "price" => "$11/mo",
      "waitlist_url" => "https://example.org/waitlist"
    })
    |> put_in(["pricing", "team"], %{
      "checkout_url" => "https://buy.stripe.com/test_team",
      "price" => "$22/seat"
    })
    |> put_in(["legal"], %{
      "privacy_url" => "https://example.org/privacy",
      "terms_url" => "https://example.org/terms",
      "entity" => "Example Corp"
    })
  end

  defp null_launch_values(config) do
    config
    |> put_in(["pricing", "pro", "waitlist_url"], nil)
    |> put_in(["legal", "privacy_url"], nil)
    |> put_in(["legal", "contact_email"], nil)
  end

  test "committed site.json has no prices or checkout links, and no entity yet", c do
    for plan <- ~w(pro team), key <- ~w(checkout_url price) do
      assert c.config["pricing"][plan] |> Map.fetch!(key) == nil
    end

    for key <- ~w(terms_url entity),
        do: assert(Map.fetch!(c.config["legal"], key) == nil)
  end

  test "committed site.json carries the waitlist, privacy and support values", c do
    assert c.config["pricing"]["pro"]["waitlist_url"] == "https://tally.so/r/0VMg0B"
    assert c.config["legal"]["contact_email"] == "support@archeto.dev"
    assert c.config["legal"]["privacy_url"] =~ "docs/privacy-policy.md"
  end

  test "the privacy policy uses the configured contact address and is out of DRAFT", c do
    policy = File.read!(Path.join(@root, "docs/privacy-policy.md"))
    assert policy =~ c.config["legal"]["contact_email"]
    refute policy =~ "DRAFT"
    refute policy =~ "[CONTACT EMAIL]"
    assert policy =~ "Tally"
    assert policy =~ "waitlist"
  end

  test "front page links Quick start, Free and Pro, the waitlist and support", c do
    html = build!(c.config) |> Path.join("index.html") |> File.read!()
    assert html =~ "docs/user/quick-start.md"
    assert html =~ "docs/user/free-and-pro.md"
    assert html =~ ~s(data-waitlist="pro" href="https://tally.so/r/0VMg0B")
    assert html =~ ~s(data-waitlist="team" href="https://tally.so/r/0VMg0B")
    assert html =~ "mailto:support@archeto.dev"
  end

  test "README links the waitlist without showing any prices" do
    readme = File.read!(Path.join(@root, "README.md"))
    assert readme =~ "https://tally.so/r/0VMg0B"
    refute readme =~ ~r/\$\s?\d/
  end

  test "build emits marketing at /, download at /download/, and seo files", c do
    out = build!(c.config)

    for f <-
          ~w(index.html download/index.html robots.txt sitemap.xml CNAME assets/marketing.css
             assets/og-image.png assets/favicon.ico assets/favicon.svg assets/apple-touch-icon.png
             assets/fonts/inter-latin-wght-normal.woff2 assets/fonts/jetbrains-mono-latin-wght-normal.woff2
             download/assets/page.css assets/page.css) do
      assert File.exists?(Path.join(out, f)), "missing #{f}"
    end

    assert File.read!(Path.join(out, "CNAME")) == "archeto.dev\n"
    assert File.read!(Path.join(out, "robots.txt")) =~ "Sitemap: https://archeto.dev/sitemap.xml"
    sitemap = File.read!(Path.join(out, "sitemap.xml"))
    assert sitemap =~ "<loc>https://archeto.dev/</loc>"
    assert sitemap =~ "<loc>https://archeto.dev/download/</loc>"

    download = File.read!(Path.join(out, "download/index.html"))
    assert download =~ "<title>Download Archeto 0.6.61</title>"
    assert download =~ ~s(href="assets/page.css")
    assert download =~ ~s(data-download="mac_arm")

    png = File.read!(Path.join(out, "assets/og-image.png"))
    assert <<137, "PNG\r\n", 26, 10, _::32, "IHDR", 1200::32, 630::32, _::binary>> = png
  end

  test "marketing page has the sections in order, meta and landmarks", c do
    html = build!(c.config) |> Path.join("index.html") |> File.read!()

    ids =
      ~w(site-nav hero showcase features how-it-works audience pricing faq final-cta site-footer)

    positions =
      for id <- ids,
          do:
            (
              assert {pos, _} = :binary.match(html, ~s(id="#{id}"))
              pos
            )

    assert positions == Enum.sort(positions)

    assert html =~ ~s(<html lang="en")
    assert html =~ ~r/<title>[^<]+<\/title>/
    assert html =~ ~s(<meta name="description")
    assert html =~ ~s(<link rel="canonical" href="https://archeto.dev/")

    for p <- ~w(og:title og:description og:image og:url og:type),
        do: assert(html =~ ~s(property="#{p}"))

    for n <- ~w(twitter:card twitter:image), do: assert(html =~ ~s(name="#{n}"))
    assert html =~ "https://archeto.dev/assets/og-image.png"
    assert html =~ "<main"
    assert html =~ "<nav"
    assert html =~ "<footer"

    assert html =~ "prefers-color-scheme" or
             File.read!(Path.join(@site, "assets/marketing.css")) =~ "prefers-color-scheme: dark"

    faqs = Regex.scan(~r/<details/, html)
    assert length(faqs) in 6..8
  end

  test "every Download link points at /download/ and nav links exist", c do
    html = build!(c.config) |> Path.join("index.html") |> File.read!()
    anchors = Regex.scan(~r/<a [^>]*>[^<]*<\/a>/, html) |> List.flatten()

    downloads = Enum.filter(anchors, &(&1 =~ ~r/>\s*Download[^<]*</))
    assert length(downloads) >= 3
    for a <- downloads, do: assert(a =~ ~s(href="/download/"), a)
    assert html =~ ~s(href="#features")
    assert html =~ ~s(href="#how-it-works")
    assert html =~ ~s(href="#pricing")
    assert html =~ "View on GitHub"
  end

  test "no third-party network references beyond github.com and the waitlist form", c do
    out = build!(c.config)

    for f <- ["index.html", "assets/marketing.css"] do
      body = out |> Path.join(f) |> File.read!()

      hosts =
        Regex.scan(~r{(?:src|href|url\()\s*=?\s*["']?https?://([^/"'\s)]+)}, body)
        |> Enum.map(&Enum.at(&1, 1))

      for h <- hosts,
          do: assert(h in ["github.com", "archeto.dev", "tally.so"], "#{f} references #{h}")
    end

    refute File.read!(Path.join(out, "index.html")) =~ ~r/<script/i
  end

  test "null pricing/legal: coming soon, no buy links, no privacy/terms, plain copyright", c do
    html = build!(null_launch_values(c.config)) |> Path.join("index.html") |> File.read!()
    assert html =~ ~s(id="plan-free")
    assert html =~ ~s(id="plan-pro")
    assert html =~ ~s(id="plan-team")
    assert length(Regex.scan(~r/Coming soon/, html)) >= 2
    refute html =~ "data-checkout"
    refute html =~ "data-waitlist"
    refute html =~ ~s(id="legal-privacy")
    refute html =~ "mailto:"
    refute html =~ ~s(id="legal-terms")
    assert html =~ "© 2026 Archeto"
  end

  test "set pricing/legal: checkout links, prices and legal links rendered", c do
    html = build!(set(c.config)) |> Path.join("index.html") |> File.read!()
    assert html =~ ~s(href="https://buy.stripe.com/test_pro")
    assert html =~ ~s(href="https://buy.stripe.com/test_team")
    assert html =~ "$11/mo"
    assert html =~ "$22/seat"
    assert html =~ ~s(href="https://example.org/privacy")
    assert html =~ ~s(href="https://example.org/terms")
    assert html =~ "© 2026 Example Corp"
    refute html =~ "© 2026 Archeto"
  end

  test "copy avoids invented proof and forbidden names", c do
    out = build!(c.config)
    html = out |> Path.join("index.html") |> File.read!() |> String.downcase()

    for bad <- ["strategy factory", "davey", "testimonial", "trusted by"] do
      refute html =~ bad, "page mentions #{bad}"
    end
  end

  test "marketing template hard-codes no product name source of truth beyond site.json" do
    refute File.read!(Path.join(@site, "marketing.html.tmpl")) =~ ~r/wardmast/i
  end

  test "waitlist link shows when only waitlist_url set" do
    config = SiteBuild.load_config(Path.join(@site, "site.json"))
    config = put_in(config, ["pricing", "pro", "waitlist_url"], "https://example.org/wl")
    template = File.read!(Path.join(@site, "marketing.html.tmpl"))
    html = SiteBuild.render_marketing(config, template)

    assert html =~ ~s(data-waitlist="pro" href="https://example.org/wl")
    assert html =~ ~s(data-waitlist="team" href="https://example.org/wl")
    refute html =~ "data-checkout"

    assert html =~ ~r/Elixir repos today/i

    [before_pro, pro_on] = String.split(html, ~s(id="plan-pro"), parts: 2)
    refute String.downcase(before_pro) =~ "kubernetes"
    assert String.downcase(pro_on) =~ "kubernetes"
    assert html =~ "For one developer beyond one box"
    assert html =~ "Per seat"
    assert html =~ "Audit export"
    refute html =~ ~r/formerly|renamed/i
    refute html =~ ~r/\$\d/
    assert html =~ "source-available"
  end

  test "default build shows no price amounts" do
    config = SiteBuild.load_config(Path.join(@site, "site.json"))
    template = File.read!(Path.join(@site, "marketing.html.tmpl"))
    refute SiteBuild.render_marketing(config, template) =~ ~r/\$\s?\d/
  end

  test "null or unset waitlist: no waitlist button" do
    config = null_launch_values(SiteBuild.load_config(Path.join(@site, "site.json")))
    template = File.read!(Path.join(@site, "marketing.html.tmpl"))
    html = SiteBuild.render_marketing(config, template)
    refute html =~ "Join the waitlist"

    {_, unset_config} = pop_in(config, ["pricing", "pro", "waitlist_url"])
    unset_html = SiteBuild.render_marketing(unset_config, template)
    refute unset_html =~ "Join the waitlist"
    refute unset_html =~ "data-waitlist"
  end
end
