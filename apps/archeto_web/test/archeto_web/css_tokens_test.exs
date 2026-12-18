defmodule ArchetoWeb.CssTokensTest do
  @moduledoc """
  Characterization test for the design-token retheme: asserts the compiled
  daisyUI theme blocks and the extra design tokens are present in app.css,
  since ExUnit can't otherwise exercise a CSS-only change.
  """
  use ExUnit.Case, async: true

  @css_path Path.expand("../../assets/css/app.css", __DIR__)

  setup do
    {:ok, css: File.read!(@css_path)}
  end

  test "dark daisyUI theme uses the design-system base ramp", %{css: css} do
    assert css =~ "name: \"dark\";"
    assert css =~ "--color-base-100: #29201D"
    assert css =~ "--color-base-200: #251D1A"
    assert css =~ "--color-base-300: #4C3B32"
    assert css =~ "--color-primary: #D28A62"
    assert css =~ "--border: 1px;"
    assert css =~ "--depth: 0;"
  end

  test "light is the ambient daisyUI default and dark opts in via prefers-color-scheme", %{
    css: css
  } do
    [dark_block, light_block] =
      ~r/@plugin "\.\.\/vendor\/daisyui-theme" \{(.*?)\n\}/s
      |> Regex.scan(css, capture: :all_but_first)
      |> Enum.map(&hd/1)

    # Dark must NOT be `default: true` — that generates a zero-specificity
    # `:where(:root)` fallback that wins ties unpredictably against anything
    # that disturbs the cascade (e.g. a browser extension toggling
    # `color-scheme`). Dark instead opts in via `prefersdark`, which daisyUI
    # compiles to a real (non-`:where`) `@media (prefers-color-scheme: dark)`
    # rule.
    assert dark_block =~ ~s(name: "dark";)
    assert dark_block =~ "default: false;"
    assert dark_block =~ "prefersdark: true;"

    assert light_block =~ ~s(name: "light";)
    assert light_block =~ "default: true;"
    assert light_block =~ "prefersdark: false;"
  end

  test "extra design tokens: light is the :root baseline, dark is explicitly scoped", %{
    css: css
  } do
    # `:root` (unscoped) is the true fallback and must carry the LIGHT ramp,
    # not dark — a bare `:root` has real specificity and previously made dark
    # the ambient "whatever's left" default.
    assert css =~ "--arb-canvas: #FAF5EF"
    assert css =~ "--arb-text-primary: #29201D"

    # Dark is redefined under an explicit, equally-scoped attribute selector...
    assert css =~ "[data-theme=\"dark\"]"

    dark_attr_block =
      Regex.run(~r/\[data-theme="dark"\]\s*\{(.*?)\n\}/s, css, capture: :all_but_first)
      |> hd()

    assert dark_attr_block =~ "--arb-canvas: #211A17"
    assert dark_attr_block =~ "--arb-text-primary: #FAF5EF"
    assert dark_attr_block =~ "--arb-live: #81CBA1"

    # ...and under a guarded prefers-color-scheme fallback, so "system" theme
    # actually follows the OS/browser preference (an explicit light choice
    # still wins via the :not() guard).
    assert css =~ "@media (prefers-color-scheme: dark)"

    media_block =
      Regex.run(
        ~r/@media \(prefers-color-scheme: dark\)\s*\{\s*:root:not\(\[data-theme="light"\]\)\s*\{(.*?)\n  \}/s,
        css,
        capture: :all_but_first
      )
      |> hd()

    assert media_block =~ "--arb-canvas: #211A17"
    assert media_block =~ "--arb-text-primary: #FAF5EF"

    assert css =~ "--row-table: 34px"
    assert css =~ "--radius-panel: 4px"
    assert css =~ "--dur-hover: 150ms"
  end

  # bd-2qqqbp: both halves of the page-inset contract are declared on `:root` at
  # zero, because the page gives up room on an edge only while something is
  # actually occupying it. The rail's half ships at zero and stays there until
  # a rail exists to set it.
  test "the page-inset contract is declared on both edges, each defaulting to zero", %{css: css} do
    root_block =
      Regex.run(~r/\n:root \{(.*?)\n\}/s, css, capture: :all_but_first)
      |> hd()

    assert root_block =~ "--session-dock-page-inset: 0px"
    assert root_block =~ "--nav-rail-page-inset: 0px"
  end

  # The copper reskin splits "primary / interactive" (copper) from "live /
  # running / success" (green): they used to be one lime colour. These tokens
  # are asserted in all three blocks so the split cannot quietly merge again.
  describe "copper brand tokens" do
    @light_tokens %{
      "--arb-accent" => "#9C4E2E",
      "--arb-accent-hover" => "#824023",
      "--arb-accent-active" => "#72341D",
      "--arb-accent-ink" => "#FFFFFF",
      "--arb-accent-soft" => "#F4E2D6",
      "--arb-live" => "#216B45",
      "--arb-live-ink" => "#FFFFFF",
      "--arb-attention" => "#805507",
      "--arb-attention-fill" => "#F1C36B",
      "--arb-attention-ink" => "#29201D",
      "--arb-info-ink" => "#FFFFFF",
      "--brand-mark" => "#B56842",
      "--shadow-float" => "0 8px 24px rgba(41, 32, 29, 0.18)",
      "--focus-ring" => "#9C4E2E"
    }

    @dark_tokens %{
      "--arb-accent" => "#D28A62",
      "--arb-accent-hover" => "#E6A77D",
      "--arb-accent-active" => "#C77B55",
      "--arb-accent-ink" => "#211A17",
      "--arb-accent-soft" => "#452C21",
      "--arb-live" => "#81CBA1",
      "--arb-live-ink" => "#211A17",
      "--arb-attention" => "#F1C36B",
      "--arb-attention-fill" => "#F1C36B",
      "--arb-attention-ink" => "#29201D",
      "--arb-info-ink" => "#211A17",
      "--brand-mark" => "#D28A62",
      "--shadow-float" => "0 8px 24px rgba(0, 0, 0, 0.5)",
      "--focus-ring" => "#E6A77D"
    }

    defp root_block(css),
      do: hd(Regex.run(~r/\n:root \{(.*?)\n\}/s, css, capture: :all_but_first))

    defp dark_blocks(css) do
      attr = hd(Regex.run(~r/\[data-theme="dark"\]\s*\{(.*?)\n\}/s, css, capture: :all_but_first))

      media =
        hd(
          Regex.run(
            ~r/@media \(prefers-color-scheme: dark\)\s*\{\s*:root:not\(\[data-theme="light"\]\)\s*\{(.*?)\n  \}/s,
            css,
            capture: :all_but_first
          )
        )

      [attr, media]
    end

    defp token(block, name) do
      case Regex.run(~r/(?:^|\n)\s*#{Regex.escape(name)}:\s*([^;]+);/, block,
             capture: :all_but_first
           ) do
        [value] -> String.trim(value)
        nil -> nil
      end
    end

    test "light :root carries the copper values", %{css: css} do
      block = root_block(css)

      for {name, value} <- @light_tokens do
        assert token(block, name) == value, "#{name} in :root"
      end
    end

    test "both dark blocks carry the copper values", %{css: css} do
      for block <- dark_blocks(css), {name, value} <- @dark_tokens do
        assert token(block, name) == value, "#{name} in a dark block"
      end
    end

    test "primary is copper and differs from live, in every theme", %{css: css} do
      root = root_block(css)
      assert token(root, "--accent-primary") == "var(--arb-accent)"
      assert token(root, "--accent-primary-ink") == "var(--arb-accent-ink)"
      assert token(root, "--text-link") == "var(--arb-accent)"
      assert token(root, "--text-link-hover") == "var(--arb-accent-hover)"

      for block <- [root | dark_blocks(css)] do
        refute token(block, "--arb-accent") == token(block, "--arb-live")
        refute token(block, "--arb-accent-ink") == nil
        refute token(block, "--arb-live") =~ "var("
        refute token(block, "--arb-live-ink") =~ "var("
      end
    end

    test "the dark blocks rely on the alias for link hover", %{css: css} do
      for block <- dark_blocks(css), do: assert(token(block, "--text-link-hover") == nil)
    end

    test "the lime accent tokens are gone", %{css: css} do
      refute css =~ "--wm-accent"
      refute css =~ "a3e635"
      refute css =~ "4d7c0f"
      refute css =~ ~r/oklch\([^)]*\s130\b/
    end

    test "the daisyUI themes carry the copper primary and the yellow attention fill", %{css: css} do
      [dark_block, light_block] =
        ~r/@plugin "\.\.\/vendor\/daisyui-theme" \{(.*?)\n\}/s
        |> Regex.scan(css, capture: :all_but_first)
        |> Enum.map(&hd/1)

      assert light_block =~ "--color-primary: #9C4E2E"
      assert light_block =~ "--color-success: #216B45"
      assert light_block =~ "--color-warning: #F1C36B"
      assert light_block =~ "--color-warning-content: #29201D"
      assert dark_block =~ "--color-primary: #D28A62"
      assert dark_block =~ "--color-success: #81CBA1"
      assert dark_block =~ "--color-warning: #F1C36B"
    end
  end

  # A `var(--x)` with no definition renders wrong in silence: the element
  # inherits its parent's colour, or falls to a hex fallback tuned for one
  # theme. This pins every design token the templates and hooks read to a
  # definition in app.css.
  test "every var(--token) the web app reads is defined in app.css", %{css: css} do
    defined =
      ~r/(--[\w-]+)\s*:/
      |> Regex.scan(css, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()

    root = Path.expand("../..", __DIR__)

    used =
      for path <-
            Path.wildcard(Path.join(root, "lib/**/*.{ex,heex}")) ++
              Path.wildcard(Path.join(root, "assets/js/*.mjs")),
          [name] <- Regex.scan(~r/var\((--[\w-]+)/, File.read!(path), capture: :all_but_first),
          # `--arb-` followed by an interpolation is a computed name (a hue picker)
          not String.ends_with?(name, "-"),
          not MapSet.member?(defined, name),
          do: {name, Path.relative_to(path, root)}

    assert used == []
  end

  test "no template reaches past the tokens for a hard-coded palette colour", %{css: _css} do
    root = Path.expand("../../lib", __DIR__)

    offenders =
      for path <- Path.wildcard(Path.join(root, "**/*.{ex,heex}")),
          not String.ends_with?(path, "provider_icon.ex"),
          line <- path |> File.read!() |> String.split("\n"),
          line =~ ~r/\b(text|bg|border)-(amber|red)-\d{3}\b|\bshadow-(sm|lg|xl)\b|oklch\(/,
          do: {Path.relative_to(path, root), String.trim(line)}

    assert offenders == []
  end

  test "Inter and JetBrains Mono are loaded from bundled local fonts" do
    css = File.read!(@css_path)
    fonts_css_path = Path.expand("../../assets/css/fonts.css", __DIR__)

    refute css =~ "fonts.googleapis.com"
    refute css =~ "fonts.gstatic.com"
    refute css =~ "Geist"
    assert css =~ ~s(--font-sans: "Inter")
    assert css =~ ~s(--font-mono: "JetBrains Mono")
    assert css =~ ~s(@import "./fonts.css")

    assert File.exists?(fonts_css_path)
    fonts_css = File.read!(fonts_css_path)
    refute fonts_css =~ "fonts.googleapis.com"
    refute fonts_css =~ "fonts.gstatic.com"
    refute fonts_css =~ "Geist"
    assert fonts_css =~ "font-family: \"Inter\""
    assert fonts_css =~ "font-family: \"JetBrains Mono\""
    assert fonts_css =~ "/fonts/inter-latin-wght-normal.woff2"
    assert fonts_css =~ "/fonts/jetbrains-mono-latin-wght-normal.woff2"

    # every font file the stylesheet names exists, and no Geist file lingers
    fonts_dir = Path.expand("../../priv/static/fonts", __DIR__)

    for [file] <- Regex.scan(~r{/fonts/([\w.-]+\.woff2)}, fonts_css, capture: :all_but_first) do
      assert File.exists?(Path.join(fonts_dir, file)), "#{file} is referenced but missing"
    end

    assert Path.wildcard(Path.join(fonts_dir, "geist-*")) == []
  end
end
