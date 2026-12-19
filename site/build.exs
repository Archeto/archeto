# Usage: elixir site/build.exs <release.json> <out-dir>
# release.json: `gh release view <tag> --json tagName,isDraft,isPrerelease,assets`
# Exit 0 = built, 3 = skipped (draft/prerelease; page left untouched).
Code.require_file("lib/site_build.ex", __DIR__)

case System.argv() do
  [release, out] ->
    case SiteBuild.build(Path.join(__DIR__, "site.json"), release, out) do
      :ok -> IO.puts("built #{out}/index.html and #{out}/download/index.html")
      {:skip, reason} -> IO.puts("skipped: #{reason}"); System.halt(3)
    end

  _ ->
    IO.puts(:stderr, "usage: elixir site/build.exs <release.json> <out-dir>")
    System.halt(2)
end
