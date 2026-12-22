# Archeto brand assets

The Archeto mark is four separate shapes whose gaps form an A, set in copper
on warm ink and ivory. Original work from the Archeto copper brand kit v1; no
third-party artwork. The wordmark is outlined lettering (a tracked Montserrat
Bold treatment, SIL OFL 1.1), so no font is needed to draw it. The geometry
lives in `archeto-mark.svg` and `ArchetoWeb.CoreComponents.Brandmark`, so a
later mark change touches only those and the rasters below.

| File | Purpose |
| --- | --- |
| `archeto-mark.svg` | The mark alone, copper on transparent, for light grounds |
| `archeto-icon.svg` | Square app icon: ivory mark on a deep-copper tile. Source for the PNG rasters |
| `archeto-wordmark-light.svg` | Horizontal lockup (mark + ARCHETO) for light backgrounds, transparent |
| `archeto-wordmark-dark.svg` | Horizontal lockup for dark backgrounds, transparent, lighter copper |
| `png/archeto-mark-{16,32,48,64,128,256,512,1024}.png` | Square tile raster icons. 16 has its own simplified drawing |
| `png/archeto-mark-maskable-512.png` | Full-bleed square with the mark inside the maskable safe zone |
| `png/archeto-apple-touch-180.png` | Full-bleed 180px, apple-touch icon |
| `favicon.ico` | 16/32/48/64 multi-size ICO (also served at `/favicon.ico`) |

Desktop/menubar shells (bd-6tif6q) can take the 16-1024 PNGs directly; 1024
is the source for `.icns`/`.ico` bundling. Tiles are square: platforms round
them, so no radius is baked in. `desktop/src-tauri/icons/` holds copies of
these rasters (a test compares the pixels): redraw those too. After a mark
change also run `elixir desktop/scripts/gen-macos-icons.exs`, which redraws the
margined macOS set in `icons/macos/`. The macOS menu-bar glyph is rasterized
from `archeto-mark.svg` when the app starts (straight-line paths only).

Colours: copper `#B56842` (the mark on light grounds), light copper `#D28A62`
(the mark on dark grounds), deep copper `#9C4E2E` (the icon tile), ink
`#29201D`, ivory `#FAF5EF`. They mirror `--brand-mark` and `--arb-accent` in
`apps/archeto_web/assets/css/app.css`.

## Rasters

The PNGs and `favicon.ico` come from the brand kit and are committed as
files; there is no generator. To redraw a size, render `archeto-icon.svg`
(for example `rsvg-convert -w 256 -h 256 archeto-icon.svg`), except at 16px:
the 16px icon is a separate drawing with wider gaps snapped to the pixel grid,
also embedded in `../favicon.svg`, which switches to it at 20px and below.
Never downscale a larger size to make it, and never run `../favicon.svg`
through an SVG optimizer that strips its `<style>` block.
