# Vendored Inter & JetBrains Mono Fonts

The dashboard serves `Inter` and `JetBrains Mono` as local static `.woff2` assets
from `apps/archeto_web/priv/static/fonts/` with no external Google Fonts
requests and no `fonts.googleapis.com` / `fonts.gstatic.com` CSP entries.

## Source & License

| Font | Upstream Package | Version | License |
|---|---|---|---|
| Inter | `@fontsource-variable/inter` | `5.3.2` | SIL Open Font License 1.1 (`LICENSE`) |
| JetBrains Mono | `@fontsource-variable/jetbrains-mono` | `5.3.1` | SIL Open Font License 1.1 (`LICENSE`) |

Tarball SHA-256 digests, as fetched from `registry.npmjs.org`:

```text
3f4591ec7f7cf1763ce7afb6dc8c4c351ae7c942f18ec344491acb231b27a409  inter-5.3.2.tgz
a442a795416f8cc3f9e85505f6651a10776c0963cba949ec3dfceefb66f2ccae  jetbrains-mono-5.3.1.tgz
```

Subsets shipped: latin, latin-ext, cyrillic, cyrillic-ext, greek, vietnamese
(Inter also greek-ext), the variable `wght` axis only.
