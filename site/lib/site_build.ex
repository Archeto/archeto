defmodule SiteBuild do
  @moduledoc """
  Builds the static download page from `site/site.json` (product name, repo,
  optional custom domain) and a release's asset list (the JSON from
  `gh release view <tag> --json tagName,isDraft,isPrerelease,assets`).

  No client-side API calls: every link is resolved here, at release time.
  """

  @required ~w(product_name tagline repo cname asset_prefix cli_name brew_tap brew_cask brew_formula verify_docs_path unsigned_docs_path)

  @installers [
    {:mac_arm, "macOS · Apple Silicon", ~r/-macos-arm64[A-Za-z-]*\.dmg$/},
    {:mac_intel, "macOS · Intel", ~r/-macos-x86_64[A-Za-z-]*\.dmg$/},
    {:linux_appimage, "Linux · AppImage", ~r/-linux-x86_64\.AppImage$/},
    {:linux_deb, "Linux · .deb (Debian/Ubuntu)", ~r/-linux-x86_64\.deb$/},
    {:linux_rpm, "Linux · .rpm (Fedora/RHEL)", ~r/-linux-x86_64\.rpm$/}
  ]

  def load_config(path) do
    config = path |> File.read!() |> JSON.decode!()
    missing = Enum.reject(@required, &Map.has_key?(config, &1))
    if missing != [], do: raise("site config missing keys: #{inspect(missing)}")
    config
  end

  @doc "True when the release must not replace the published page."
  def skip?(release) do
    release["isDraft"] == true or release["isPrerelease"] == true or
      Regex.match?(~r/^v?\d+\.\d+\.\d+-/, release["tagName"] || "")
  end

  @doc "Returns `{:ok, html}` or `{:skip, reason}`."
  def render(config, release, template) do
    if skip?(release) do
      {:skip, "#{release["tagName"]} is a draft or prerelease"}
    else
      {:ok, fill(template, config, release)}
    end
  end

  def installers(config, release) do
    names = Enum.map(release["assets"] || [], & &1["name"])
    prefix = config["asset_prefix"] <> "-"

    for {key, label, re} <- @installers do
      name = Enum.find(names, &(String.starts_with?(&1, prefix) and Regex.match?(re, &1)))

      %{
        key: key,
        label: label,
        name: name,
        url: name && asset_url(config, release, name),
        sha_url: name && (name <> ".sha256") in names && asset_url(config, release, name <> ".sha256"),
        unsigned: not is_nil(name) and String.contains?(name, "unsigned")
      }
    end
  end

  defp asset_url(config, release, name),
    do: "https://github.com/#{config["repo"]}/releases/download/#{release["tagName"]}/#{name}"

  defp esc(v) do
    v
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp fill(template, config, release) do
    tag = release["tagName"]
    repo = config["repo"]
    items = installers(config, release)
    repo_url = "https://github.com/#{repo}"

    unsigned_note =
      if Enum.any?(items, & &1.unsigned) do
        """
        <aside id="unsigned-note" class="note">
          <strong>macOS builds are not yet signed or notarised.</strong>
          On first launch macOS will refuse to open the app: right-click (or Control-click) it in Applications,
          choose <b>Open</b>, then confirm <b>Open</b> in the dialog. Only do this for a file whose checksum matches.
          <a href="#{repo_url}/blob/main/#{config["unsigned_docs_path"]}">Details</a>
        </aside>
        """
      else
        ""
      end

    vars = %{
      "product_name" => esc(config["product_name"]),
      "tagline" => esc(config["tagline"]),
      "version" => esc(String.trim_leading(tag, "v")),
      "tag" => esc(tag),
      "release_url" => esc("#{repo_url}/releases/tag/#{tag}"),
      "verify_url" => esc("#{repo_url}/blob/main/#{config["verify_docs_path"]}"),
      "downloads" => Enum.map_join(items, "\n", &download_card/1),
      "unsigned_note" => unsigned_note,
      "install_sh" =>
        esc("curl -fsSL #{repo_url}/releases/latest/download/install.sh | sh"),
      "brew_cask" => esc("brew install --cask #{config["brew_tap"]}/#{config["brew_cask"]}"),
      "brew_formula" => esc("brew install #{config["brew_tap"]}/#{config["brew_formula"]}"),
      "cli_name" => esc(config["cli_name"])
    }

    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn whole, key ->
      Map.get(vars, key) || raise "unknown template variable #{whole}"
    end)
  end

  defp download_card(%{name: nil} = i) do
    ~s(<div class="card missing" data-platform="#{i.key}"><h3>#{esc(i.label)}</h3><p>Not available in this release.</p></div>)
  end

  defp download_card(i) do
    sha = if i.sha_url, do: ~s( · <a href="#{esc(i.sha_url)}">sha256</a>), else: ""

    """
    <div class="card" data-platform="#{i.key}">
      <h3>#{esc(i.label)}</h3>
      <a class="btn" href="#{esc(i.url)}" data-download="#{i.key}">Download</a>
      <p class="file"><code>#{esc(i.name)}</code>#{sha}</p>
    </div>
    """
  end

  @doc """
  Renders the marketing front page. Pricing buttons and legal links come from
  the optional `pricing` / `legal` objects in site.json; null hides or disables.
  """
  def render_marketing(config, template) do
    repo_url = "https://github.com/#{config["repo"]}"
    legal = config["legal"] || %{}
    name = esc(config["product_name"])

    vars = %{
      "product_name" => name,
      "site_url" => "https://#{String.trim(config["cname"])}/",
      "repo_url" => esc(repo_url),
      "docs_url" => esc("#{repo_url}/blob/main/docs/user/index.md"),
      "quick_start_url" => esc("#{repo_url}/blob/main/docs/user/quick-start.md"),
      "free_and_pro_url" => esc("#{repo_url}/blob/main/docs/user/free-and-pro.md"),
      "release_notes_url" => esc("#{repo_url}/releases"),
      "verify_url" => esc("#{repo_url}/blob/main/#{config["verify_docs_path"]}"),
      "license_url" => esc("#{repo_url}/blob/main/LICENSE"),
      "pricing_cards" => pricing_cards(config),
      "legal_links" => legal_links(legal),
      "contact_link" => contact_link(legal),
      "copyright" => "© 2026 " <> esc(present(legal["entity"]) || config["product_name"])
    }

    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn whole, key ->
      Map.get(vars, key) || raise "unknown template variable #{whole}"
    end)
  end

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
  defp present(_), do: nil

  defp contact_link(legal) do
    case present(legal["contact_email"]) do
      nil -> ""
      email -> ~s(            <li><a id="contact-link" href="mailto:#{esc(email)}">Contact</a></li>)
    end
  end

  defp legal_links(legal) do
    [{"privacy_url", "legal-privacy", "Privacy"}, {"terms_url", "legal-terms", "Terms"}]
    |> Enum.flat_map(fn {key, id, label} ->
      case present(legal[key]) do
        nil -> []
        url -> [~s(            <li><a id="#{id}" href="#{esc(url)}">#{label}</a></li>)]
      end
    end)
    |> Enum.join("\n")
  end

  defp pricing_cards(config) do
    pricing = config["pricing"] || %{}

    free = """
              <article class="plan" id="plan-free">
                <span class="tier">Free</span>
                <h3>Archeto core</h3>
                <p class="blurb">The full core on one machine, for one person, self-hosted.</p>
                <ul>
                  <li>Ticket board</li>
                  <li>Workers on your own machine</li>
                  <li>ReviewGate</li>
                  <li>Merge queue</li>
                  <li>Dashboard, desktop app and CLI</li>
                  <li>MCP tools for your coordinator agent</li>
                </ul>
                <p class="fine">Elixir repos today.</p>
                <a class="btn" href="/download/">Download</a>
              </article>
    """

    pro =
      paid_card("pro", "Pro", "For one developer beyond one box.", ["Remote execution (Kubernetes worker nodes)", "Account pools", "More than one active tracker"], pricing)

    team =
      paid_card("team", "Team", "Per seat.", ["Users and SSO", "Merge policy", "Audit export", "Review engagements"], pricing)

    Enum.join([free, pro, team], "\n")
  end

  defp paid_card(key, label, line, features, pricing) do
    plan = pricing[key] || %{}
    url = present(plan["checkout_url"])
    price = present(plan["price"])
    waitlist = present(plan["waitlist_url"]) || present(get_in(pricing, ["pro", "waitlist_url"]))
    verb = if key == "team", do: "Subscribe", else: "Buy"

    price_html = if price, do: ~s(<p class="price">#{esc(price)}</p>), else: ""

    {status, button} =
      cond do
        url ->
          {"", ~s(<a class="btn" data-checkout="#{key}" href="#{esc(url)}">#{verb}</a>)}

        waitlist ->
          {~s(<p class="fine">Coming soon</p>),
           ~s(<a class="btn secondary" data-waitlist="#{key}" href="#{esc(waitlist)}">Join the waitlist</a>)}

        true ->
          {~s(<p class="fine">Coming soon</p>), ""}
      end

    list_html =
      if features == [] do
        ""
      else
        items = Enum.map_join(features, "\n", &"                  <li>#{esc(&1)}</li>")
        "<ul>\n" <> items <> "\n                </ul>"
      end

    """
              <article class="plan" id="plan-#{key}">
                <span class="tier">#{label}</span>
                <h3>#{label}</h3>
                <p class="blurb">#{esc(line)}</p>
                #{price_html}
                #{list_html}
                #{status}
                #{button}
              </article>
    """
  end

  @doc "Writes index.html (marketing), download/index.html, assets, SEO files and (when configured) CNAME into `out`."
  def build(config_path, release_path, out) do
    dir = Path.dirname(config_path)
    config = load_config(config_path)
    release = release_path |> File.read!() |> JSON.decode!()
    template = File.read!(Path.join(dir, "index.html.tmpl"))

    case render(config, release, template) do
      {:ok, html} ->
        File.mkdir_p!(out)
        File.mkdir_p!(Path.join(out, "download/assets"))
        File.write!(Path.join(out, "download/index.html"), html)
        File.cp_r!(Path.join(dir, "assets"), Path.join(out, "assets"))
        # The download page links its assets relatively (assets/page.css).
        for f <- ~w(page.css page.js) do
          File.cp_r!(Path.join(dir, "assets/" <> f), Path.join(out, "download/assets/" <> f))
        end

        marketing = File.read!(Path.join(dir, "marketing.html.tmpl"))
        File.write!(Path.join(out, "index.html"), render_marketing(config, marketing))
        write_seo(config, out)
        File.write!(Path.join(out, ".nojekyll"), "")

        case String.trim(config["cname"]) do
          "" -> :ok
          cname -> File.write!(Path.join(out, "CNAME"), cname <> "\n")
        end

        :ok

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  defp write_seo(config, out) do
    site = "https://#{String.trim(config["cname"])}"

    File.write!(Path.join(out, "robots.txt"), "User-agent: *\nAllow: /\n\nSitemap: #{site}/sitemap.xml\n")

    File.write!(Path.join(out, "sitemap.xml"), """
    <?xml version="1.0" encoding="UTF-8"?>
    <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
      <url><loc>#{site}/</loc></url>
      <url><loc>#{site}/download/</loc></url>
    </urlset>
    """)
  end
end
