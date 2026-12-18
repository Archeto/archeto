defmodule ArchetoWeb.CoreComponents.Brandmark do
  @moduledoc """
  The Archeto brandmark: the copper A mark (four separate shapes whose gaps
  form an A) and the horizontal lockup, the mark beside an outlined ARCHETO.

  Geometry is copied verbatim from the Archeto copper brand kit
  (`priv/static/brand/archeto-mark.svg`, `archeto-wordmark-light.svg` and the
  16px drawing embedded in `priv/static/favicon.svg`); do not re-derive
  coordinates from screenshots. The word is outlined paths, never live text,
  so it needs no font and is always uppercase.

  Colours come from the `--brand-mark` / `--arb-text-primary` design tokens
  (the `accent` tone), so the mark themes with light/dark mode.
  """
  use Phoenix.Component

  # The mark, in a 340x250 box.
  @mark_width 340
  @mark_height 250
  @mark_paths [
    "M143 0H197L276 136H200L170 77L140 136H64Z",
    "M55 152H132L80 250H0Z",
    "M208 152H285L340 250H260Z",
    "M132 200H208L234 250H106Z"
  ]

  # The simplified drawing for sizes under 20px (the same one `favicon.svg`
  # switches to), in the 64x64 favicon space. Its shapes span x 4..60,
  # y 8..52.
  @small_paths [
    "M26 8L38 8L50 32L38.4 32L32 18.8L25.6 32L14 32Z",
    "M12 36L25.2 36L16 52L4 52Z",
    "M38.8 36L52 36L60 52L48 52Z",
    "M26 44L38 44L42 52L22 52Z"
  ]

  # The lockup: a 1225x250 box holding the mark, then the word. The glyphs
  # are `{x offset, path}` pairs drawn inside the word group's transform.
  @lockup_width 1225
  @lockup_height 250
  @word_transform "translate(395 75.5) scale(0.136740331 -0.136740331) translate(9 -712)"
  @word_glyphs [
    {"0", "M-9 0 303 700H463L776 0H606L350 618H414L157 0ZM147 150 190 273H550L594 150Z"},
    {"921.0",
     "M83 0V700H382Q528 700 609.0 632.5Q690 565 690 446Q690 368 653.0 311.5Q616 255 548.0 225.0Q480 195 386 195H173L245 266V0ZM528 0 353 254H526L703 0ZM245 248 173 324H377Q452 324 489.0 356.5Q526 389 526 446Q526 504 489.0 536.0Q452 568 377 568H173L245 645Z"},
    {"1811.0",
     "M418 -12Q337 -12 267.5 14.5Q198 41 147.0 90.0Q96 139 67.5 205.0Q39 271 39 350Q39 429 67.5 495.0Q96 561 147.5 610.0Q199 659 268.0 685.5Q337 712 419 712Q510 712 583.5 680.5Q657 649 707 588L603 492Q567 533 523.0 553.5Q479 574 427 574Q378 574 337.0 558.0Q296 542 266.0 512.0Q236 482 219.5 441.0Q203 400 203 350Q203 300 219.5 259.0Q236 218 266.0 188.0Q296 158 337.0 142.0Q378 126 427 126Q479 126 523.0 146.5Q567 167 603 209L707 113Q657 52 583.5 20.0Q510 -12 418 -12Z"},
    {"2690.0", "M563 0V700H725V0ZM83 0V700H245V0ZM233 287V424H575V287Z"},
    {"3653.0", "M83 0V700H612V570H244V130H625V0ZM232 292V418H569V292Z"},
    {"4479.0", "M228 0V568H4V700H614V568H390V0Z"},
    {"5252.0",
     "M423 -12Q340 -12 269.5 15.0Q199 42 147.5 91.0Q96 140 67.5 206.0Q39 272 39 350Q39 428 67.5 494.0Q96 560 148.0 609.0Q200 658 270.0 685.0Q340 712 422 712Q505 712 574.5 685.0Q644 658 695.5 609.0Q747 560 776.0 494.5Q805 429 805 350Q805 272 776.0 205.5Q747 139 695.5 90.5Q644 42 574.5 15.0Q505 -12 423 -12ZM422 126Q469 126 508.5 142.0Q548 158 578.0 188.0Q608 218 624.5 259.0Q641 300 641 350Q641 400 624.5 441.0Q608 482 578.5 512.0Q549 542 509.0 558.0Q469 574 422 574Q375 574 335.5 558.0Q296 542 266.0 512.0Q236 482 219.5 441.0Q203 400 203 350Q203 301 219.5 259.5Q236 218 265.5 188.0Q295 158 335.0 142.0Q375 126 422 126Z"}
  ]

  # Under this height (px) the mark's gaps stop resolving: icons switch to the
  # simplified drawing, and a lockup becomes the icon instead.
  @min_height 20

  # The deep-copper tile and ivory mark shared by the `tile` tone and the favicon.
  @tile_bg "#9C4E2E"
  @ivory "#FAF5EF"

  @doc """
  Renders the Archeto brandmark.

  ## Examples

      <.brandmark form="icon" size={32} tone="accent" />
      <.brandmark form="wordmark" size={140} tone="mono" />
  """
  attr(:form, :string,
    default: "icon",
    values: ~w(icon wordmark),
    doc: "icon renders the mark, wordmark renders the horizontal lockup (mark plus ARCHETO)"
  )

  attr(:size, :integer,
    default: 32,
    doc:
      "icon form: rendered width in px (a `tile` is square, so its edge; the simplified " <>
        "drawing replaces the full mark below 20px). wordmark form: rendered width in px " <>
        "(a lockup that would be under 20px tall renders the icon instead)"
  )

  attr(:tone, :string,
    default: "accent",
    values: ~w(accent inverse mono tile),
    doc:
      "accent follows the theme; inverse is for dark grounds; mono is currentColor; " <>
        "tile is the ivory mark on the deep-copper app-icon square"
  )

  attr(:class, :string, default: nil)
  attr(:rest, :global)

  def brandmark(%{form: "wordmark"} = assigns), do: wordmark(assigns)
  def brandmark(assigns), do: icon(assigns)

  defp wordmark(%{size: size} = assigns) do
    height = size * @lockup_height / @lockup_width

    if height < @min_height do
      icon(assign(assigns, :size, trunc(height)))
    else
      assigns =
        assigns
        |> assign(:colors, tone_colors(assigns.tone))
        |> assign(:height, Float.round(height, 1))
        |> assign(:mark_paths, @mark_paths)
        |> assign(:word_transform, @word_transform)
        |> assign(:word_glyphs, @word_glyphs)
        |> assign(:lockup_width, @lockup_width)
        |> assign(:lockup_height, @lockup_height)

      ~H"""
      <svg
        viewBox={"0 0 #{@lockup_width} #{@lockup_height}"}
        width={@size}
        height={@height}
        role="img"
        aria-label="Archeto"
        class={@class}
        {@rest}
      >
        <rect
          :if={@colors.tile_bg}
          width={@lockup_width}
          height={@lockup_height}
          fill={@colors.tile_bg}
        />
        <g fill={@colors.mark}>
          <path :for={d <- @mark_paths} d={d} />
        </g>
        <g fill={@colors.word} transform={@word_transform}>
          <path :for={{x, d} <- @word_glyphs} transform={"translate(#{x} 0)"} d={d} />
        </g>
      </svg>
      """
    end
  end

  # The tile: a square, the mark centred in it at the favicon's proportions.
  defp icon(%{tone: "tile", size: size} = assigns) do
    assigns = assign(assigns, :colors, tone_colors("tile"))

    if size < @min_height do
      assigns = assign(assigns, :small_paths, @small_paths)

      ~H"""
      <svg
        viewBox="0 0 64 64"
        width={@size}
        height={@size}
        role="img"
        aria-label="Archeto"
        class={@class}
        {@rest}
      >
        <rect width="64" height="64" fill={@colors.tile_bg} />
        <g fill={@colors.mark}>
          <path :for={d <- @small_paths} d={d} />
        </g>
      </svg>
      """
    else
      assigns = assign(assigns, :mark_paths, @mark_paths)

      ~H"""
      <svg
        viewBox="0 0 64 64"
        width={@size}
        height={@size}
        role="img"
        aria-label="Archeto"
        class={@class}
        {@rest}
      >
        <rect width="64" height="64" fill={@colors.tile_bg} />
        <g transform="translate(5.76 12.7059) scale(0.15435294)" fill={@colors.mark}>
          <path :for={d <- @mark_paths} d={d} />
        </g>
      </svg>
      """
    end
  end

  defp icon(%{size: size} = assigns) when size < @min_height do
    assigns =
      assigns
      |> assign(:colors, tone_colors(assigns.tone))
      |> assign(:height, Float.round(size * 44 / 56, 1))
      |> assign(:small_paths, @small_paths)

    ~H"""
    <svg
      viewBox="4 8 56 44"
      width={@size}
      height={@height}
      role="img"
      aria-label="Archeto"
      class={@class}
      {@rest}
    >
      <g fill={@colors.mark}>
        <path :for={d <- @small_paths} d={d} />
      </g>
    </svg>
    """
  end

  defp icon(assigns) do
    assigns =
      assigns
      |> assign(:colors, tone_colors(assigns.tone))
      |> assign(:height, Float.round(assigns.size * @mark_height / @mark_width, 1))
      |> assign(:mark_paths, @mark_paths)
      |> assign(:mark_width, @mark_width)
      |> assign(:mark_height, @mark_height)

    ~H"""
    <svg
      viewBox={"0 0 #{@mark_width} #{@mark_height}"}
      width={@size}
      height={@height}
      role="img"
      aria-label="Archeto"
      class={@class}
      {@rest}
    >
      <g fill={@colors.mark}>
        <path :for={d <- @mark_paths} d={d} />
      </g>
    </svg>
    """
  end

  defp tone_colors("accent"),
    do: %{mark: "var(--brand-mark)", word: "var(--arb-text-primary)", tile_bg: nil}

  defp tone_colors("inverse"), do: %{mark: "#D28A62", word: @ivory, tile_bg: nil}
  defp tone_colors("mono"), do: %{mark: "currentColor", word: "currentColor", tile_bg: nil}
  defp tone_colors("tile"), do: %{mark: @ivory, word: @ivory, tile_bg: @tile_bg}
end
