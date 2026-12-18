# Archeto copper reskin — handoff for Claude Code

Move the Archeto dashboard (`apps/archeto_web`) from the old lime-and-slate look to the copper brand. The app's components already read shared design tokens, so most of this is new values in `assets/css/app.css`. The rest is a new brandmark and brand assets, two fonts, and a short list of places that bypass the tokens.

**What's in this folder** (`archeto-copper-handoff/`)

| Path | What |
| --- | --- |
| `HANDOFF.md` | This file. The spec. |
| `repo/` | Ready-made files, each at the path it takes in the Archeto repo. Copy `repo/apps/...` over the checkout's `apps/...`. |
| `repo/apps/archeto_web/priv/static/` | `favicon.svg`, `favicon.ico`, `images/` (apple-touch, 192, 512), `brand/` (mark, icon, lockups, `favicon.ico`, `README.md`, every PNG size), `fonts/` (Inter and JetBrains Mono woff2, `LICENSE`). |
| `repo/apps/archeto_web/assets/css/fonts.css` | Replaces the Geist `fonts.css` as is. |
| `repo/apps/archeto_web/assets/vendor/fonts/README.md` | Replaces the font provenance note, with SHA-256 digests. |
| `reference/copper-tokens.css` | Every token line for §2, grouped by the block it goes in. |
| `reference/design-system-README.md`, `design-system-tokens.json` | The design system's brand book and tokens, for reference. Their names (`color-*`) differ from the app's (`--arb-*`); Appendix A maps them. |
| `../archeto-brand/` | The original brand kit (all logo variants, social images), if you need anything else. |

The design system itself (https://claude.ai/artifact/2XRStoZecRLnVexghhCEvX) is private to Ryan. You don't need it: everything is in this folder.

Every value in Appendix A was checked for contrast (Appendix C). Don't adjust values by eye; if one looks wrong on screen, flag it to Ryan.

**Repo rules apply.** Follow `CLAUDE.md`. In particular, the live coordinator runs on port 4848 on this host. Never kill processes by pattern; if you boot a server to look at the result, use another port and stop it by its PID.

## 1. Decisions already made

| Topic | Decision |
| --- | --- |
| Palette | Copper brand kit v1: copper on warm ink and ivory, light and dark. |
| Interface font | Inter (replaces Geist). |
| Mono font | JetBrains Mono (replaces Geist Mono). Used for IDs, data, eyebrows, logs and the terminal. |
| Primary / interactive color | Copper: `--arb-accent`, deep copper in light, light copper in dark. |
| Live / running / success | Green, from the kit's success color. **No longer the same color as primary.** |
| Needs attention | Text, icons and dots use `--arb-attention` (dark amber in light). Solid shapes that hold text use the new `--arb-attention-fill` (yellow) under `--arb-attention-ink`, so they never read as copper. |
| Fail, info | The kit's danger and info colors. |
| Proposal (purple), done (gray) | Not in the kit. Purple is kept, re-tuned for the warm grounds; done becomes warm gray. |
| Links | Copper (`--text-link: var(--arb-accent)`), per the kit. Info blue stays for informational status. |
| Shadows | One shadow, `--shadow-float`, for layers that float over content (menus, popovers, toasts, dialogs, the open nav rail, session dock windows), always with a border edge. Nothing else gets a shadow. Warm and lighter in light; unchanged strength in dark. |
| Focus ring | Solid `--focus-ring` (kit focus color). It used to be 25–30% alpha, which fails 3:1. `--ring-focus` keeps its shape and becomes solid. |
| Logo | The copper A mark and outlined ARCHETO wordmark replace `[/]` and `[archeto]`. |
| Unchanged | Spacing, row and control heights, radii, motion, type sizes, layout, the nav rail and dock contracts. |

## 2. Token values — `assets/css/app.css`

Change values only; keep every selector, the light `:root` baseline, both dark blocks (the `prefers-color-scheme` one and `[data-theme="dark"]`) and their indentation. `test/archeto_web/css_tokens_test.exs` parses those blocks with regexes.

1. **Color tokens.** In `:root` (light) and in BOTH dark blocks, replace the base ramp, text ramp, state hues and terminal values with Appendix A. Add the new tokens marked "new" in each of the three blocks.
2. **Delete `--wm-accent` and `--wm-accent-ink`** in all three blocks. `--arb-live` and `--arb-live-ink` become plain values (Appendix A), no longer `var(--wm-accent)`.
3. **Semantic aliases** in `:root` (the other aliases are unchanged):

```css
  --accent-primary: var(--arb-accent);
  --accent-primary-ink: var(--arb-accent-ink);
  --text-link: var(--arb-accent);
  --text-link-hover: var(--arb-accent-hover);
  --focus-ring: #9C4E2E;
```

   In both dark blocks, `--text-link-hover` is removed (the alias handles it) and `--focus-ring: #E6A77D;` replaces the old alpha value.

4. **Fonts:**

```css
  --font-sans: "Inter", system-ui, -apple-system, "Segoe UI", sans-serif;
  --font-mono: "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
```

5. **Shadow.** In `:root`, replace `--shadow-float: 0 8px 24px oklch(0% 0 0 / 0.45);` with

```css
  --shadow-float: 0 8px 24px rgba(41, 32, 29, 0.18);
```

   and add `--shadow-float: 0 8px 24px rgba(0, 0, 0, 0.5);` to both dark blocks. Today it is one value for both themes; 45% black looks heavy and gray on ivory.

6. **daisyUI theme blocks** (the two `@plugin "../vendor/daisyui-theme"` blocks). Replace the `--color-*` lines only; keep `name`, `default`, `prefersdark`, `color-scheme`, radii, sizes, `--border`, `--depth`, `--noise`.

Light:

```css
  --color-base-100: #FFFFFF;
  --color-base-200: #F2E8DF;
  --color-base-300: #D6C6B9;
  --color-base-content: #362B28;
  --color-primary: #9C4E2E;
  --color-primary-content: #FFFFFF;
  --color-secondary: #756359;
  --color-secondary-content: #FFFFFF;
  --color-accent: #6B4BA8;
  --color-accent-content: #FFFFFF;
  --color-neutral: #FFFFFF;
  --color-neutral-content: #29201D;
  --color-info: #265A8A;
  --color-info-content: #FFFFFF;
  --color-success: #216B45;
  --color-success-content: #FFFFFF;
  --color-warning: #F1C36B;
  --color-warning-content: #29201D;
  --color-error: #A92E34;
  --color-error-content: #FFFFFF;
```

Dark:

```css
  --color-base-100: #29201D;
  --color-base-200: #251D1A;
  --color-base-300: #4C3B32;
  --color-base-content: #EFE8E0;
  --color-primary: #D28A62;
  --color-primary-content: #211A17;
  --color-secondary: #B9A497;
  --color-secondary-content: #211A17;
  --color-accent: #B9A3EB;
  --color-accent-content: #211A17;
  --color-neutral: #352A25;
  --color-neutral-content: #FAF5EF;
  --color-info: #9BC6F3;
  --color-info-content: #211A17;
  --color-success: #81CBA1;
  --color-success-content: #211A17;
  --color-warning: #F1C36B;
  --color-warning-content: #29201D;
  --color-error: #F5A0A0;
  --color-error-content: #211A17;
```

   Note that daisyUI's `warning` is now the yellow fill with dark text. `badge-warning` and `alert-warning` are correct as they are. A bare `text-warning` would be yellow text on ivory. Its one use, `live/skill_index_live.ex:454`, becomes `text-[var(--arb-attention)]`.

7. **Leftover lime.** Grep `oklch(... 130)`, `a3e635`, `4d7c0f` and `wm-accent` across the web app afterwards; nothing should remain (see §6 for the terminal's JS fallbacks).

## 3. Primary and live are now different colors

Until now `--accent-primary` was `var(--arb-live)`, so lime meant both "primary action" and "running/healthy". They split:

- **`--arb-live` (green)** means running, healthy, succeeded, approved, ready. Nearly all of its 72 uses across 22 files mean exactly that (the live badge, running dots, check icons, quota bars, approve verdicts, "Ready" labels), so leave them.
- **Brand or interactive uses switch to `--accent-primary`.** The ones found: the brandmark (replaced in §7) and the markdown checkbox `accent-color: var(--arb-live)` in `app.css` (`.markdown-body li > input[type="checkbox"]`). While you're in each file, check whether any other `--arb-live` use is really "selected" or "primary" rather than a state, and switch it.
- **Primary button hover:** `core.ex` `button_variant_class("primary")` uses `hover:brightness-[1.06]`. Use `hover:bg-[var(--arb-accent-hover)]` and `active:bg-[var(--arb-accent-active)]` instead; the kit defines those states and its contrast checks rely on them.
- **Danger button hover** (`core.ex`, `button_variant_class("danger")`) has the only raw oklch literal in the templates, `hover:bg-[oklch(70%_0.19_22_/_0.2)]`. Make it `hover:bg-[var(--arb-fail)] hover:text-[var(--arb-fail-ink)]`.
- `difficulty_meter` (`data.ex`, `bg-primary`) becomes copper bars. That's intended.

## 4. Attention: text versus fill

In light mode the kit's amber (`#805507`) sits almost on top of copper (`#9C4E2E`): about 0.07 apart in OKLab, with 1.1:1 contrast between them. As text with a word it reads fine. As a solid fill it looks like a primary button. So:

- **Text, icons, borders and small dots** keep `--arb-attention`. That's 59 text and 16 border uses: no change. A dot is a graphic and needs 3:1 against its ground, which the yellow fill can't give on ivory (1.6:1), so `worker_index_live.ex:400` `status_dot_class(:waiting)` stays `bg-[var(--arb-attention)]`.
- **Solid shapes that hold text** move to `bg-[var(--arb-attention-fill)]` with `text-[var(--arb-attention-ink)]`:
  - `components/core_components/core.ex:78`, the `"attention"` button variant (background and border).
  - `components/layouts.ex:369`, the unread count badge on the coordinator inbox. Its text color is currently `--surface-chrome`, which becomes `--arb-attention-ink`.
  - `live/worker_detail_live.ex:1239`, the solid attention "Open PR" button.
- `live/task_detail_live.ex:4705` is an outline (attention border and text), so it stays as it is.

## 5. Fonts

- **Provided:** `repo/.../priv/static/fonts/` holds the 13 variable woff2 files (latin, latin-ext, cyrillic, cyrillic-ext, greek, vietnamese; Inter also greek-ext) and a combined OFL `LICENSE`. `repo/.../assets/css/fonts.css` and `repo/.../assets/vendor/fonts/README.md` replace the current ones. They come from `@fontsource-variable/inter` 5.3.2 and `@fontsource-variable/jetbrains-mono` 5.3.1; digests are in that README.
- They're self-hosted like Geist, so the CSP (`font-src 'self' data:`, see `router.ex:23`) stays as it is. Never load them from Google Fonts or a CDN.
- Delete the `geist-*` files from `priv/static/fonts/`, and update `THIRD_PARTY_NOTICES.md` and the `router.ex:23` comment.
- The terminal (`assets/js/session_terminal.mjs`) reads `--font-mono`, so it picks up JetBrains Mono. `assets/js/session_dock_size.mjs` measures the real cell width once the font loads; confirm the side panel still fits 80 columns, since JetBrains Mono is 0.6em per cell (7.8px at 13px).
- Update the "Geist and Geist Mono are loaded from bundled local fonts" test in `css_tokens_test.exs` to the new families.

## 6. Bugs and leaks to fix while you're here

**Variables the templates use but `app.css` never defines.** These already render wrong today: the element inherits its parent's color, or shows a dark-only hex fallback even in light mode. Replace each at its call sites, and don't add aliases:

| Used | Replace with | Where |
| --- | --- | --- |
| `--text-primary` (52 uses) | `--text-title` | 23 files: `capacity_components.ex`, `session_readiness.ex`, `layouts.ex` and 20 LiveViews (grep `var(--text-primary)`). Not to be confused with daisyUI's `text-primary` class. |
| `--surface-sunken` | `--surface-field` | `attachments_panel.ex`, `task_detail_live.ex` |
| `--surface-raised` | `--surface-card` | `navigation.ex`, `run_index_live.ex` |
| `--surface-hover` | `--arb-raised-hover` | `session_dock_live.ex` |
| `--text-danger`, `--status-error`, `--arb-danger` | `--arb-fail-text` | `preview_panel.ex`, `session_dock_live.ex`, `settings_live.ex` |
| `--arb-danger-bg` | `--arb-fail-wash` | `session_dock_live.ex` |
| `--text-ghost` | `--arb-text-ghost` | `session_dock_live.ex` |
| `--border-subtle` | `--arb-line-soft` | `session_dock_live.ex` |
| `--arb-ok-text` | `--arb-live` | `workspace_detail/tracker_config_component.ex` |
| `--radius-card`, `--radius-md` | `--radius-panel` | `nodes_live.ex`; `reports_live.ex`, `usage_live.ex` (`--radius-md` resolves to Tailwind's 6px, off the 2/3/4px scale) |
| `--ease-in-out` | `--arb-ease-in-out` | `board_live.ex` (resolves to Tailwind's curve, not Archeto's) |

**Hard-coded colors that bypass the tokens:**

- `live/session_dock_live.ex:2060, 2072, 2073, 2082, 2185` and `live/board_live.ex:1613`: `text-amber-500`, `bg-amber-500/15` and `text-red-500` become `--arb-attention`, `--arb-attention-wash` and `--arb-fail-text`.
- `live/session_dock_live.ex:2210, 2490, 2766`: hex fallbacks inside `var()` (`#16181d`, `#3a1d1d`, `#f87171`, `#e5484d`). Once the tokens exist, drop the fallbacks.
- `assets/js/session_terminal.mjs:44`: `FALLBACK_THEME` (lime cursor `#a3e635` and slate colors). Set it to the light terminal values in Appendix A.
- `assets/js/attention_notifier.mjs:54` draws a `#d93025` red dot onto the favicon. On the new deep-copper tile, red on copper is hard to see. Give the dot a 2px `#FAF5EF` ring, and use `#A92E34` for the fill.
- Leave `provider_icon.ex`'s hexes alone: those are other companies' logo colors.

**Shadows that bypass the token.** Floating layers that use Tailwind's built-in shadows switch to `shadow-[var(--shadow-float)]`, and keep (or gain) a `border-[var(--border-default)]` edge:

- `live/session_dock_live.ex:1189, 1628, 1654, 2011, 2709`: `shadow-lg`.
- `components/layouts.ex:398`: the fixed right-hand drawer, `shadow-xl`.
- `live/nodes_live.ex:1112`: the dialog, `shadow-xl`. This line also uses the undefined `--radius-card` from the table above.

The ones that already use the token stay as they are: `core.ex:370`, `feedback.ex:592` (toast), `layouts.ex:956` (dropdown) and the nav rail rules in `app.css`.

Cards and panels that don't float lose their shadow, since depth comes from ground and border: `live/skill_index_live.ex:440` (`shadow-sm` on the edit card) and `live/providers_live.ex:964` (`shadow shadow-sm`).

## 7. Brandmark and brand assets

**`components/core_components/brandmark.ex`.** Rewrite it around the copper mark, and keep the API so `layouts.ex:157` (`form="wordmark" size={120}`) and `layouts.ex:169` (`form="icon" size={26}`) keep working:

- `form="icon"` renders the four-piece mark (Appendix B). Below 20px, use the simplified 16px drawing (Appendix B, `small`), the same one the favicon uses.
- `form="wordmark"` renders the horizontal lockup: mark plus outlined ARCHETO, from `archeto-horizontal-*.svg`, 1225×250. `size` stays the width. At 120px wide it is 24.5px tall, above the 20px minimum. If the lockup would be under 20px tall, render the icon instead. The word is outlined paths, never live text, and it is uppercase.
- Tones, colored by token so the logo follows the theme:
  - `accent`: mark `var(--brand-mark)`, word `var(--arb-text-primary)`. Add `--brand-mark: #B56842` to `:root` and `--brand-mark: #D28A62` to both dark blocks. The dark file uses the lighter copper.
  - `inverse`: the dark-ground variant, mark `#D28A62` and word `#FAF5EF`.
  - `mono`: everything `currentColor`.
  - `tile`: a `#9C4E2E` square with the mark in `#FAF5EF`, matching the favicon.
  - Drop the bracket-only opacity rules.
- Rewrite `test/archeto_web/components/core_components/brandmark_test.exs` for the new geometry and tones. The "always lowercase", "live text" and stroke-width tests no longer apply.

**Static files.** All provided under `repo/.../priv/static/`, at the current paths, so `root.html.heex` doesn't change. Copy them over. For reference, they came from the brand kit like this:

- `priv/static/favicon.svg` and `favicon.ico` come from `favicon/`. Use these exact files: `favicon.svg` switches to the 16px drawing by itself, so don't run it through an SVG optimizer.
- `priv/static/images/apple-touch-icon.png`, `icon-192.png` and `icon-512.png` come from `favicon/`.
- `priv/static/brand/`:
  - `archeto-mark.svg` is `svg/archeto-mark-light.svg`, plus a new `archeto-icon.svg`, the copper tile `svg/archeto-icon-copper.svg`.
  - `archeto-wordmark-light.svg` and `archeto-wordmark-dark.svg` become `svg/archeto-horizontal-light.svg` and `archeto-horizontal-dark.svg`.
  - `png/archeto-mark-{16,32,48,64}.png` come from `favicon/favicon-*.png`; 512 from `favicon/icon-512.png`; 1024 from `png/archeto-icon-copper.png`.
  - 128 and 256 were rendered from `svg/archeto-icon-copper.svg` with `rsvg-convert`.
  - The maskable icon is `favicon/maskable-512.png`; apple-touch 180 is `favicon/apple-touch-icon.png`.
  - The tiles are square; platforms round them, so don't bake in a radius.
- **Retire `scripts/gen_brand_icons.exs`.** It rasterizes the old rectangle geometry and can't draw the new mark. The new `priv/static/brand/README.md` is provided and says so. Update the citation in `docs/rename/archeto.md:277`.
- **`test/archeto_web/brand_assets_test.exs`:** the kit's `favicon.ico` holds 16, 32, 48 and 64, so update the `[16, 32, 48]` assertion (or drop the 64 frame). "README lists every brand file" and "no legacy name" should still pass.

## 8. Ryan's call — don't change without asking

- **P1 next to the primary button.** `priority_tag` draws P0 and P1 as solid `badge-error`. In light mode that red is close to the copper of a primary button: the board shows a P1 chip right under "New ticket". The words carry the meaning, so the default is to leave it. If Ryan wants more separation, P1 could become `badge-error badge-outline`.
- **Don't switch status chips to `badge-soft`.** I tried it on the live dashboard: daisyUI's soft style uses the warning color as the text color, and yellow text on a pale ground is unreadable.

## 9. Check your work

- Run the affected tests, per `CLAUDE.md`: `css_tokens_test.exs`, `brand_assets_test.exs`, `components/core_components/*_test.exs` (core, data, domain, feedback, brandmark), `layouts_test.exs`, `csp_test.exs`, `status_helpers_test.exs`, `live/providers_live_test.exs`, `live/quota_topbar_test.exs` and `live/worker_detail_live_test.exs`. Several assert class names or token strings that this change touches.
- Grep for leftovers: `wm-accent`, `oklch(` in `lib/`, `a3e635`, `amber-500`, `red-500`, `Geist`, `shadow-sm`, `shadow-lg`, `shadow-xl`, and each undefined variable in §6.
- If you can look at it in a browser (own port, PID-tracked, never 4848), check both themes on `/`, `/tasks`, a ticket page, `/usage`, `/workers` and the session dock's terminal. Expect:
  - copper only on primary buttons, links, selection, focus and difficulty bars;
  - green for live and running;
  - yellow chips for needs-attention;
  - no lime anywhere.
- Add the new tokens to `css_tokens_test.exs` so the split between primary and live can't quietly merge again.

## 10. Afterwards

Once this lands, the design system can be re-synced from the code (its "Sync from GitHub" flow). That replaces its placeholder component cards with Archeto's real components.

---

## Appendix A — color values

Hex, light and dark. The OKLCH originals are replaced outright. Every `*-edge` keeps Archeto's convention of the base color at partial alpha (`66` = 40%).

| Token | Light | Dark | |
| --- | --- | --- | --- |
| `--arb-canvas` | `#FAF5EF` | `#211A17` |
| `--arb-canvas-sunken` | `#FDFAF7` | `#231B18` |
| `--arb-chrome` | `#F2E8DF` | `#251D1A` |
| `--arb-panel` | `#FFFFFF` | `#29201D` |
| `--arb-panel-alt` | `#FFFFFF` | `#2D231F` |
| `--arb-raised` | `#FFFFFF` | `#352A25` |
| `--arb-raised-hover` | `#F6EFE7` | `#3D302A` |
| `--arb-line` | `#D6C6B9` | `#4C3B32` |
| `--arb-line-soft` | `#E6DBD1` | `#40322B` |
| `--arb-line-strong` | `#917F73` | `#A08777` |
| `--arb-text-primary` | `#29201D` | `#FAF5EF` |
| `--arb-text-body` | `#362B28` | `#EFE8E0` |
| `--arb-text-muted` | `#6E5E55` | `#C4B4A8` |
| `--arb-text-faint` | `#756359` | `#B9A497` |
| `--arb-text-ghost` | `#AEA299` | `#706159` |
| `--arb-accent` | `#9C4E2E` | `#D28A62` | new
| `--arb-accent-hover` | `#824023` | `#E6A77D` | new
| `--arb-accent-active` | `#72341D` | `#C77B55` | new
| `--arb-accent-ink` | `#FFFFFF` | `#211A17` | new
| `--arb-accent-soft` | `#F4E2D6` | `#452C21` | new
| `--arb-live` | `#216B45` | `#81CBA1` |
| `--arb-live-wash` | `#E3F1E7` | `#233D2E` |
| `--arb-live-edge` | `#216B4566` | `#81CBA166` |
| `--arb-live-ink` | `#FFFFFF` | `#211A17` |
| `--arb-fail` | `#A92E34` | `#F5A0A0` |
| `--arb-fail-wash` | `#FBE5E4` | `#48282A` |
| `--arb-fail-edge` | `#A92E3466` | `#F5A0A066` |
| `--arb-fail-ink` | `#FFFFFF` | `#211A17` |
| `--arb-info` | `#265A8A` | `#9BC6F3` |
| `--arb-info-wash` | `#E4EDF8` | `#233446` |
| `--arb-info-edge` | `#265A8A66` | `#9BC6F366` |
| `--arb-info-ink` | `#FFFFFF` | `#211A17` | new
| `--arb-fail-text` | `#A92E34` | `#F5A0A0` |
| `--arb-attention` | `#805507` | `#F1C36B` |
| `--arb-attention-fill` | `#F1C36B` | `#F1C36B` | new
| `--arb-attention-ink` | `#29201D` | `#29201D` |
| `--arb-attention-wash` | `#FFF0C8` | `#41341F` |
| `--arb-attention-edge` | `#80550766` | `#F1C36B66` |
| `--arb-proposal` | `#6B4BA8` | `#B9A3EB` |
| `--arb-proposal-ink` | `#FFFFFF` | `#211A17` |
| `--arb-proposal-wash` | `#EDE9F5` | `#40353E` |
| `--arb-proposal-edge` | `#6B4BA866` | `#B9A3EB66` |
| `--arb-done` | `#756359` | `#B9A497` |
| `--arb-done-wash` | `#F2E8DF` | `#352A25` |
| `--arb-done-edge` | `#D6C6B9` | `#4C3B32` |
| `--arb-term-bg` | `#FFFFFF` | `#130E0C` |
| `--arb-term-fg` | `#29201D` | `#E9E1D9` |
| `--arb-term-cursor` | `#9C4E2E` | `#D28A62` |
| `--arb-term-selection` | `#D6C6B999` | `#4C3B3299` |
| `--focus-ring` | `#9C4E2E` | `#E6A77D` |

Also add `--brand-mark: #B56842` (light) and `#D28A62` (dark) for the logo (§7), and set `--shadow-float` to `0 8px 24px rgba(41, 32, 29, 0.18)` (light) and `0 8px 24px rgba(0, 0, 0, 0.5)` (dark) (§2).

## Appendix B — logo geometry

Mark (340×250 viewBox; copper `#B56842` on light, `#D28A62` on dark):

```svg
<svg xmlns="http://www.w3.org/2000/svg" width="340" height="250" viewBox="0 0 340 250" role="img"><title>Archeto mark</title><g transform="translate(0 0) scale(1.00000000)" fill="#B56842"><path d="M143 0H197L276 136H200L170 77L140 136H64Z"/><path d="M55 152H132L80 250H0Z"/><path d="M208 152H285L340 250H260Z"/><path d="M132 200H208L234 250H106Z"/></g></svg>
```

Horizontal lockup, light (1225×250; the mark group, then the outlined wordmark):

```svg
<svg xmlns="http://www.w3.org/2000/svg" width="1225" height="250" viewBox="0 0 1225 250" role="img"><title>ARCHETO</title><g transform="translate(0 0) scale(1.00000000)" fill="#B56842"><path d="M143 0H197L276 136H200L170 77L140 136H64Z"/><path d="M55 152H132L80 250H0Z"/><path d="M208 152H285L340 250H260Z"/><path d="M132 200H208L234 250H106Z"/></g><g fill="#29201D" transform="translate(395 75.5) scale(0.136740331 -0.136740331) translate(9 -712)"><path transform="translate(0 0)" d="M-9 0 303 700H463L776 0H606L350 618H414L157 0ZM147 150 190 273H550L594 150Z"/><path transform="translate(921.0 0)" d="M83 0V700H382Q528 700 609.0 632.5Q690 565 690 446Q690 368 653.0 311.5Q616 255 548.0 225.0Q480 195 386 195H173L245 266V0ZM528 0 353 254H526L703 0ZM245 248 173 324H377Q452 324 489.0 356.5Q526 389 526 446Q526 504 489.0 536.0Q452 568 377 568H173L245 645Z"/><path transform="translate(1811.0 0)" d="M418 -12Q337 -12 267.5 14.5Q198 41 147.0 90.0Q96 139 67.5 205.0Q39 271 39 350Q39 429 67.5 495.0Q96 561 147.5 610.0Q199 659 268.0 685.5Q337 712 419 712Q510 712 583.5 680.5Q657 649 707 588L603 492Q567 533 523.0 553.5Q479 574 427 574Q378 574 337.0 558.0Q296 542 266.0 512.0Q236 482 219.5 441.0Q203 400 203 350Q203 300 219.5 259.0Q236 218 266.0 188.0Q296 158 337.0 142.0Q378 126 427 126Q479 126 523.0 146.5Q567 167 603 209L707 113Q657 52 583.5 20.0Q510 -12 418 -12Z"/><path transform="translate(2690.0 0)" d="M563 0V700H725V0ZM83 0V700H245V0ZM233 287V424H575V287Z"/><path transform="translate(3653.0 0)" d="M83 0V700H612V570H244V130H625V0ZM232 292V418H569V292Z"/><path transform="translate(4479.0 0)" d="M228 0V568H4V700H614V568H390V0Z"/><path transform="translate(5252.0 0)" d="M423 -12Q340 -12 269.5 15.0Q199 42 147.5 91.0Q96 140 67.5 206.0Q39 272 39 350Q39 428 67.5 494.0Q96 560 148.0 609.0Q200 658 270.0 685.0Q340 712 422 712Q505 712 574.5 685.0Q644 658 695.5 609.0Q747 560 776.0 494.5Q805 429 805 350Q805 272 776.0 205.5Q747 139 695.5 90.5Q644 42 574.5 15.0Q505 -12 423 -12ZM422 126Q469 126 508.5 142.0Q548 158 578.0 188.0Q608 218 624.5 259.0Q641 300 641 350Q641 400 624.5 441.0Q608 482 578.5 512.0Q549 542 509.0 558.0Q469 574 422 574Q375 574 335.5 558.0Q296 542 266.0 512.0Q236 482 219.5 441.0Q203 400 203 350Q203 301 219.5 259.5Q236 218 265.5 188.0Q295 158 335.0 142.0Q375 126 422 126Z"/></g></svg>
```

The 16px drawing (`small`) uses the 64×64 favicon coordinate space; scale it to the icon's size:

```svg
<g class="s" fill="#FAF5EF"><path d="M26 8L38 8L50 32L38.4 32L32 18.8L25.6 32L14 32Z"/><path d="M12 36L25.2 36L16 52L4 52Z"/><path d="M38.8 36L52 36L60 52L48 52Z"/><path d="M26 44L38 44L42 52L22 52Z"/></g>
```

## Appendix C — contrast checked

WCAG 2 ratios computed on the Appendix A values. Targets are 4.5:1 for text and 3:1 for borders and focus rings. All 158 pairs checked pass; the key ones are listed here.

| Theme | Foreground | Background | Ratio | Target |
| --- | --- | --- | ---: | ---: |
| light | `arb-text-muted` | `arb-canvas` | 5.71 | 4.5 |
| light | `arb-text-muted` | `arb-panel` | 6.19 | 4.5 |
| light | `arb-text-muted` | `arb-raised` | 6.19 | 4.5 |
| light | `arb-text-faint` | `arb-canvas` | 5.26 | 4.5 |
| light | `arb-text-faint` | `arb-panel` | 5.70 | 4.5 |
| light | `arb-text-faint` | `arb-raised` | 5.70 | 4.5 |
| light | `arb-accent` | `arb-canvas` | 5.47 | 4.5 |
| light | `arb-accent` | `arb-panel` | 5.93 | 4.5 |
| light | `arb-accent` | `arb-raised` | 5.93 | 4.5 |
| light | `arb-live` | `arb-canvas` | 5.95 | 4.5 |
| light | `arb-live` | `arb-panel` | 6.45 | 4.5 |
| light | `arb-live` | `arb-raised` | 6.45 | 4.5 |
| light | `arb-attention` | `arb-canvas` | 6.02 | 4.5 |
| light | `arb-attention` | `arb-panel` | 6.52 | 4.5 |
| light | `arb-attention` | `arb-raised` | 6.52 | 4.5 |
| light | `arb-fail-text` | `arb-canvas` | 6.19 | 4.5 |
| light | `arb-fail-text` | `arb-panel` | 6.71 | 4.5 |
| light | `arb-fail-text` | `arb-raised` | 6.71 | 4.5 |
| light | `arb-proposal` | `arb-canvas` | 6.06 | 4.5 |
| light | `arb-proposal` | `arb-panel` | 6.57 | 4.5 |
| light | `arb-proposal` | `arb-raised` | 6.57 | 4.5 |
| light | `arb-line-strong` | `arb-canvas` | 3.53 | 3 |
| light | `arb-line-strong` | `arb-panel` | 3.83 | 3 |
| light | `arb-line-strong` | `arb-raised` | 3.83 | 3 |
| light | `focus-ring` | `arb-canvas` | 5.47 | 3 |
| light | `focus-ring` | `arb-panel` | 5.93 | 3 |
| light | `focus-ring` | `arb-raised` | 5.93 | 3 |
| dark | `arb-text-muted` | `arb-canvas` | 8.52 | 4.5 |
| dark | `arb-text-muted` | `arb-panel` | 7.92 | 4.5 |
| dark | `arb-text-muted` | `arb-raised` | 6.92 | 4.5 |
| dark | `arb-text-faint` | `arb-canvas` | 7.20 | 4.5 |
| dark | `arb-text-faint` | `arb-panel` | 6.69 | 4.5 |
| dark | `arb-text-faint` | `arb-raised` | 5.84 | 4.5 |
| dark | `arb-accent` | `arb-canvas` | 6.17 | 4.5 |
| dark | `arb-accent` | `arb-panel` | 5.73 | 4.5 |
| dark | `arb-accent` | `arb-raised` | 5.00 | 4.5 |
| dark | `arb-live` | `arb-canvas` | 8.97 | 4.5 |
| dark | `arb-live` | `arb-panel` | 8.33 | 4.5 |
| dark | `arb-live` | `arb-raised` | 7.28 | 4.5 |
| dark | `arb-attention` | `arb-canvas` | 10.42 | 4.5 |
| dark | `arb-attention` | `arb-panel` | 9.68 | 4.5 |
| dark | `arb-attention` | `arb-raised` | 8.45 | 4.5 |
| dark | `arb-fail-text` | `arb-canvas` | 8.51 | 4.5 |
| dark | `arb-fail-text` | `arb-panel` | 7.90 | 4.5 |
| dark | `arb-fail-text` | `arb-raised` | 6.90 | 4.5 |
| dark | `arb-proposal` | `arb-canvas` | 7.76 | 4.5 |
| dark | `arb-proposal` | `arb-panel` | 7.21 | 4.5 |
| dark | `arb-proposal` | `arb-raised` | 6.30 | 4.5 |
| dark | `arb-line-strong` | `arb-canvas` | 5.08 | 3 |
| dark | `arb-line-strong` | `arb-panel` | 4.72 | 3 |
| dark | `arb-line-strong` | `arb-raised` | 4.13 | 3 |
| dark | `focus-ring` | `arb-canvas` | 8.32 | 3 |
| dark | `focus-ring` | `arb-panel` | 7.73 | 3 |
| dark | `focus-ring` | `arb-raised` | 6.75 | 3 |
| light | `arb-live` | `arb-live-wash` | 5.53 | 4.5 |
| light | `arb-fail` | `arb-fail-wash` | 5.57 | 4.5 |
| light | `arb-info` | `arb-info-wash` | 6.10 | 4.5 |
| light | `arb-attention` | `arb-attention-wash` | 5.76 | 4.5 |
| light | `arb-proposal` | `arb-proposal-wash` | 5.50 | 4.5 |
| light | `arb-accent-ink` | `arb-accent` | 5.93 | 4.5 |
| light | `arb-accent-ink` | `arb-accent-hover` | 7.76 | 4.5 |
| light | `arb-accent-ink` | `arb-accent-active` | 9.44 | 4.5 |
| light | `arb-live-ink` | `arb-live` | 6.45 | 4.5 |
| light | `arb-fail-ink` | `arb-fail` | 6.71 | 4.5 |
| light | `arb-info-ink` | `arb-info` | 7.21 | 4.5 |
| light | `arb-attention-ink` | `arb-attention-fill` | 9.68 | 4.5 |
| light | `arb-proposal-ink` | `arb-proposal` | 6.57 | 4.5 |
| dark | `arb-live` | `arb-live-wash` | 6.18 | 4.5 |
| dark | `arb-fail` | `arb-fail-wash` | 6.46 | 4.5 |
| dark | `arb-info` | `arb-info-wash` | 7.13 | 4.5 |
| dark | `arb-attention` | `arb-attention-wash` | 7.35 | 4.5 |
| dark | `arb-proposal` | `arb-proposal-wash` | 5.29 | 4.5 |
| dark | `arb-accent-ink` | `arb-accent` | 6.17 | 4.5 |
| dark | `arb-accent-ink` | `arb-accent-hover` | 8.32 | 4.5 |
| dark | `arb-accent-ink` | `arb-accent-active` | 5.22 | 4.5 |
| dark | `arb-live-ink` | `arb-live` | 8.97 | 4.5 |
| dark | `arb-fail-ink` | `arb-fail` | 8.51 | 4.5 |
| dark | `arb-info-ink` | `arb-info` | 9.61 | 4.5 |
| dark | `arb-attention-ink` | `arb-attention-fill` | 9.68 | 4.5 |
| dark | `arb-proposal-ink` | `arb-proposal` | 7.76 | 4.5 |
