defmodule ArchetoWeb.CoreComponents.BrandmarkTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import ArchetoWeb.CoreComponents.Brandmark

  @mark_paths [
    "M143 0H197L276 136H200L170 77L140 136H64Z",
    "M55 152H132L80 250H0Z",
    "M208 152H285L340 250H260Z",
    "M132 200H208L234 250H106Z"
  ]

  @small_paths [
    "M26 8L38 8L50 32L38.4 32L32 18.8L25.6 32L14 32Z",
    "M12 36L25.2 36L16 52L4 52Z",
    "M38.8 36L52 36L60 52L48 52Z",
    "M26 44L38 44L42 52L22 52Z"
  ]

  defp has_all_paths?(html, paths), do: Enum.all?(paths, &(html =~ ~s(d="#{&1}")))

  describe "icon form" do
    test "renders the four-piece copper A mark" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "accent")

      assert html =~ ~s(viewBox="0 0 340 250")
      assert has_all_paths?(html, @mark_paths)
      refute has_all_paths?(html, @small_paths)
    end

    test "keeps the mark's proportions: size is the width, the height follows" do
      html = render_component(&brandmark/1, form: "icon", size: 34, tone: "accent")

      assert html =~ ~s(width="34")
      assert html =~ ~s(height="25.0")
    end

    test "below 20px it switches to the simplified 16px drawing" do
      html = render_component(&brandmark/1, form: "icon", size: 16, tone: "accent")

      assert has_all_paths?(html, @small_paths)
      refute has_all_paths?(html, @mark_paths)
      assert html =~ ~s(viewBox="4 8 56 44")
    end

    test "20px is the first size that uses the full mark" do
      assert render_component(&brandmark/1, form: "icon", size: 20, tone: "accent") =~
               ~s(d="#{hd(@mark_paths)}")

      assert render_component(&brandmark/1, form: "icon", size: 19, tone: "accent") =~
               ~s(d="#{hd(@small_paths)}")
    end

    test "is drawn in filled shapes only: no strokes, no live text, no brackets" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "accent")

      refute html =~ "stroke"
      refute html =~ "<text"
      refute html =~ "opacity"
      refute html =~ "Geist"
    end

    test "is labelled for assistive tech" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "accent")

      assert html =~ ~s(role="img")
      assert html =~ ~s(aria-label="Archeto")
    end

    test "accent tone reads the mark colour from the theme tokens" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "accent")

      assert html =~ ~s|fill="var(--brand-mark)"|
      refute html =~ "--arb-live"
    end

    test "inverse tone is the light copper on dark grounds" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "inverse")

      assert html =~ ~s(fill="#D28A62")
    end

    test "mono tone is currentColor" do
      html = render_component(&brandmark/1, form: "icon", size: 32, tone: "mono")

      assert html =~ ~s(fill="currentColor")
      refute html =~ "opacity"
    end

    test "tile tone is the ivory mark on a square deep-copper tile" do
      html = render_component(&brandmark/1, form: "icon", size: 64, tone: "tile")

      assert html =~ ~s(viewBox="0 0 64 64")
      assert html =~ ~s(width="64" height="64")
      assert html =~ ~s(fill="#9C4E2E")
      assert html =~ ~s(fill="#FAF5EF")
      assert has_all_paths?(html, @mark_paths)
      # platforms round the tile; no radius is baked in
      refute html =~ "rx="
    end

    test "the tile also switches to the simplified drawing below 20px" do
      html = render_component(&brandmark/1, form: "icon", size: 16, tone: "tile")

      assert html =~ ~s(fill="#9C4E2E")
      assert has_all_paths?(html, @small_paths)
      refute has_all_paths?(html, @mark_paths)
    end

    test "passes class and global attributes through" do
      html =
        render_component(&brandmark/1,
          form: "icon",
          size: 32,
          tone: "accent",
          class: "shrink-0",
          "data-role": "mark"
        )

      assert html =~ ~s(class="shrink-0")
      assert html =~ ~s(data-role="mark")
    end
  end

  describe "wordmark form" do
    test "renders the horizontal lockup: the mark beside outlined letters" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "accent")

      refute html =~ "<img"
      refute html =~ "<text"
      assert html =~ ~s(viewBox="0 0 1225 250")
      assert has_all_paths?(html, @mark_paths)
      # seven outlined glyphs: A R C H E T O
      assert length(Regex.scan(~r/<path[^>]*transform="translate\([\d.]+ 0\)"/, html)) == 7
    end

    test "size is the width and the height keeps the 1225x250 proportions" do
      html = render_component(&brandmark/1, form: "wordmark", size: 120, tone: "accent")

      assert html =~ ~s(width="120")
      assert html =~ ~s(height="24.5")
    end

    test "never draws the word as live text, so it cannot be lowercased or re-fonted" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "accent")

      refute html =~ ~r/>archeto</i
      refute html =~ "font-family"
    end

    test "accent tone: the mark is the brand copper, the word the theme's text colour" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "accent")

      assert html =~ ~s|fill="var(--brand-mark)"|
      assert html =~ ~s|fill="var(--arb-text-primary)"|
    end

    test "inverse tone: light copper mark, ivory word" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "inverse")

      assert html =~ ~s(fill="#D28A62")
      assert html =~ ~s(fill="#FAF5EF")
    end

    test "mono tone draws everything in currentColor" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "mono")

      assert html =~ ~s(fill="currentColor")
      refute html =~ "var(--"
      refute html =~ "opacity"
    end

    test "tile tone sits the ivory lockup on the deep-copper ground" do
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "tile")

      assert html =~ ~s(fill="#9C4E2E")
      assert html =~ ~s(fill="#FAF5EF")
    end

    test "a lockup that would be under 20px tall renders the icon instead" do
      # 97px wide is 19.8px tall
      html = render_component(&brandmark/1, form: "wordmark", size: 97, tone: "accent")

      refute html =~ ~s(viewBox="0 0 1225 250")
      assert html =~ ~s(viewBox="4 8 56 44")
    end

    test "98px wide is the narrowest lockup: 20px tall" do
      html = render_component(&brandmark/1, form: "wordmark", size: 98, tone: "accent")

      assert html =~ ~s(viewBox="0 0 1225 250")
    end

    test "the layout's 120px lockup clears the 20px minimum height" do
      html = render_component(&brandmark/1, form: "wordmark", size: 120, tone: "accent")

      assert html =~ ~s(viewBox="0 0 1225 250")
    end
  end

  describe "brand files" do
    @brand_dir Path.expand("../../../../priv/static/brand", __DIR__)

    test "the component's geometry is the shipped SVG's geometry" do
      for file <- ["archeto-mark.svg", "archeto-wordmark-light.svg", "archeto-wordmark-dark.svg"] do
        svg = File.read!(Path.join(@brand_dir, file))

        for d <- @mark_paths, do: assert(svg =~ ~s(d="#{d}"), "#{file} lacks #{d}")
      end

      lockup = File.read!(Path.join(@brand_dir, "archeto-wordmark-light.svg"))
      html = render_component(&brandmark/1, form: "wordmark", size: 160, tone: "accent")

      for [d] <-
            Regex.scan(~r/<path transform="translate\([\d.]+ 0\)" d="([^"]+)"/, lockup,
              capture: :all_but_first
            ) do
        assert html =~ ~s(d="#{d}")
      end
    end

    test "favicon.svg embeds the same simplified drawing the component uses" do
      favicon = File.read!(Path.join(@brand_dir, "../favicon.svg"))

      assert has_all_paths?(favicon, @small_paths)
    end
  end
end
