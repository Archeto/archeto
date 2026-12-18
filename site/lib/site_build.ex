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

  @doc "Writes index.html, assets and (when configured) CNAME into `out`."
  def build(config_path, release_path, out) do
    dir = Path.dirname(config_path)
    config = load_config(config_path)
    release = release_path |> File.read!() |> JSON.decode!()
    template = File.read!(Path.join(dir, "index.html.tmpl"))

    case render(config, release, template) do
      {:ok, html} ->
        File.mkdir_p!(out)
        File.write!(Path.join(out, "index.html"), html)
        File.cp_r!(Path.join(dir, "assets"), Path.join(out, "assets"))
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
end
