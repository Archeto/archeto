Archeto is sharp geometry in copper on warm ink and ivory. Its product is a dense operations console: keep surfaces plain, corners tight and copper scarce, so the mark, the main action and the states that need a person stand out.

## Name

- Write **Archeto** in text, with one capital.
- The all-capitals ARCHETO belongs to the logo files alone. Never set it in live type to stand in for the logo; use the files in `Logos`.

## Logo

The mark is four separate shapes whose gaps form the A.

- Use `archeto-horizontal-light.svg` on light grounds and `archeto-horizontal-dark.svg` on dark ones. The dark file has a lighter copper for contrast, so never recolor the light file.
- Leave clear space of at least a quarter of the mark's height.
- Use the mark alone in compact spaces such as the nav rail, and the favicon files from 16 to 32px.
- No gradients, glows, shadows, outlines or stretching. Use the single-ink files only where one ink is all you have.

## Color

Reach for `color-*` tokens in interfaces and `brand-*` tokens in brand artwork. The `brand-*` values never change with the theme; the `color-*` values do.

- **Copper is the action, never a state.** `color-accent` fills the primary button and marks links, selection, focus and difficulty bars. `brand-copper` itself reaches only 3.9:1 on ivory and stays in the logo.
- **Live and running are green:** `color-live`, the kit's success green. A running worker, the live badge and the in-progress card edge never use copper.
- **Needs attention is yellow when filled.** Chips, badges and the attention button use `color-attention-fill` under `color-attention-ink`. Text and icons use `color-warning`. In light, `color-warning` and `color-accent` are nearly the same brown, so never fill with `color-warning`.
- **Failed is red, always with a word or icon.** `color-danger` sits close to copper and to green in lightness.
- **Proposals are purple** (`color-proposal`, on `color-proposal-bg`); **closed and done** fade to `color-done`.
- Text on an accent, live, info or danger fill is `color-on-accent`, never a fixed white.
- Build depth with ground, not shadow: `color-bg` for the page, `color-surface` for panels and cards, `color-surface-raised` for hover and chrome.
- **One shadow, for floating layers only.** Menus, popovers, toasts, dialogs, the open nav rail and session dock windows take `shadow-float` plus a `color-border` edge. Cards, panels, buttons and the logo never get a shadow. In dark the shadow barely shows, so the edge does the separating.
- `color-border` is a quiet divider. Anything people click or type in needs `color-border-strong`.

Archeto maps its states onto these tones: backlog, idle and closed are neutral; running, active and merging are info; waiting, verifying and proposed take the attention fill; queued, succeeded and merged are success; failed and rejected are danger; P0 and P1 are danger.

## Themes

Set `data-theme="light"` or `data-theme="dark"` on the root element, or leave it off to follow the system. Set `color-scheme` with it so native controls match. Check every screen in both.

## Type

Inter sets the interface. JetBrains Mono sets data: IDs, hashes, figures, timestamps, commands, logs and eyebrows. Montserrat appears only as outlines inside the logo.

- Interface text is `text-body` at 13px; rendered markdown is `text-prose`.
- One `text-page-title` per page. Step down through `text-section` and `text-card-title` without skipping; the board's cards use `text-card-title-dense`.
- Figures sit in `text-data` with tabular numerals, right-aligned in columns.
- **Eyebrows are the one place for capitals:** column headers, lane names and labels above figures, in `text-eyebrow` (mono, tracked 0.12em). Everything else is sentence case, buttons and tags included.
- `text-display` and `text-lead` are for the landing and docs pages only.

## Space and shape

- Spacing runs on a 4px grid, `space-1` to `space-14`. Use `space-4` inside panels, `space-6` between them and `space-8` between sections.
- Controls are `control-sm` (28px) in toolbars and rows, `control-md` (34px) by default, and `control-lg` (44px) on touch screens. Table rows are `row-table`.
- Corners stay tight to match the mark: `radius-chip` for chips and tags, `radius-field` for controls, `radius-panel` for panels and cards. `radius-pill` is only for status dots, counts and the live badge.
- Brand artwork may cut blocks at the slope of the mark's legs, about 60° from the baseline, with even gaps between them. Keep that out of interface controls.

## States

- **Focus:** a 2px solid `color-focus` ring, offset 2px, on everything that takes the keyboard. Never remove it, and never draw it at partial opacity.
- **Hover:** accent fills move to `color-accent-hover`; quiet items move to `color-surface-raised` or `color-accent-soft`.
- **Selected:** `color-accent-soft`, with `aria-selected` or `aria-current` set.
- **Disabled:** `color-surface-raised` with `color-text-faint`. Don't fade with opacity.

## Icons

Archeto's interface icons are Heroicons, drawn as a currentColor mask through the `icon` component; never hand-draw one. Provider icons keep their makers' colors. The five status glyphs here are drawn with square ends to match the mark. The mark is a logo, not an icon: never use it as a bullet, loader or button. No emoji.

## Components

The live components are Archeto's own Phoenix function components in `ArchetoWeb.CoreComponents`: `button`, `status_chip`, `priority_tag`, `difficulty_meter`, `panel`, `task_card`, `live_badge`, `quota_bar`, `toast`, `data_table` and the rest. They read the app's `--arb-*` and semantic tokens, which carry the values in this system. The cards here show the same rules in plain HTML with `arc-` classes from `project/components/bundle.css`; read a card's guidelines before building something new.
