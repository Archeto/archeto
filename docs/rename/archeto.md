# Rename plan: Wardmast -> Archeto

Status: R1 (the bridge) and R2 (the internals rename) are released. R3 (the surface:
CLI, MCP, copy, brand) is in this release; see "What R2 did" under phase 2 and
"What R3 did" under phase 3. R4 (distribution) is described under "What R4 did" in
<<<<<<< HEAD
phase 3 and R5 (the install footprint) under "What R5 did" in phase 4; the R5
operator runbook is `docs/migrate-to-archeto.md`; R6 (the cluster chart move) has
`docs/migrate-to-archeto-cluster.md`. The remaining releases follow
this document.
=======
"What R3 did" under phase 3 (R4 and R7 are recorded after it). R5, R6 and R8 follow this document.
>>>>>>> 6c926f95b ([ARC-R7] Desktop app: product name Archeto, Archeto-<version> installers with Wardmast- twins, frozen bundle/keychain/login-item ids)
=======
phase 3, R7 (the desktop app) after it, and R5 (the install footprint) under "What R5
did" in phase 4; the R5 operator runbook is `docs/migrate-to-archeto.md`. The
remaining releases follow this document.
>>>>>>> 191f75e11 ([ARC-R7] Resolve rename doc conflict markers after rebase)
Source: epic bd-nq9fkd (GitHub #1869), built on the readiness catalog bd-btywwq
(2026-12-15). This file is the in-repo source for R2-R8; change it in the same PR
as any change to the plan.

## 1. Decisions (operator, 2026-12-16: the name is FINAL)

The product is renamed **Wardmast -> Archeto**. The operator owns the GitHub org
**Archeto** (github.com/Archeto; org names are case-insensitive) and the domain
**archeto.dev**.

- Display name `Archeto`. Modules `Archeto.*` / `ArchetoWeb.*`; OTP apps
  `archeto`, `archeto_web`, `archeto_cli`, `archeto_release_env`; release name
  `archeto`.
- Env prefix `ARCHETO_`, with the fallback chain `ARCHETO_` -> `WARDMAST_` ->
  `ARB_` -> `ARBITER_`. Data home `~/.archeto`; unit `archeto.service`; env file
  `archeto.env`.
- MCP server name `archeto`. CLI binary `archeto` (the short alias is pending an
  operator decision, tracked in R0). `ward` and `wm` become deprecation shims.
- GitHub: transfer `Wardmast/wardmast` -> `Archeto/archeto` (redirects cover git,
  API and web); tap `Archeto/homebrew-tap`; images `ghcr.io/archeto/*`. Pages and
  the k8s label domain use `archeto.dev`.
- **Shim lifetime.** Every Wardmast-era shim stays at least 4 releases after the
  install-footprint release (R5) AND until at least **2027-03-31**, whichever is
  later. The retirement ticket (R8) carries the date.
- **12-15 ruling still holds.** Do NOT build a central `Brand` module or a
  `brand.json` generator, and do not single-source module names. Use the scripted
  rename (rule table plus rehearsal) instead.
- **Never rename a running dogfooded coordinator in place (L11).** Renames happen
  in worktrees, ship as releases, and the coordinator deploys them.

## 2. Sequencing

R1 (bridge, release A) must be **released and deployed** before R2 merges. R2
(the mechanical internals rename) touches nearly every file, so it is dispatched
only in a coordinator-arranged freeze window with no other PRs open. Each phase
ships as its own release (L3); never ship R2 and R5 together.

| Ticket | Release | What |
|---|---|---|
| R0 | none | Operator pre-flight: trademark, legal entity for PRIVACY.md, GitHub App / OAuth app names, `wardmast.dev` keep-or-drop, CLI short alias. |
| R1 | A "bridge" | Dual-accept both names everywhere; rename nothing visible. This PR. |
| R2 | B "internals" | Scripted rename of umbrella apps, OTP apps, modules, release name; `bin/wardmast` shim; tarball-root audit; stored module-string backfill. |
| R3 | C "surface" | `archeto` CLI plus `ward`/`wm` shims, MCP server name `archeto` plus `install mcp --migrate`, UI copy, brand assets, docs/README. |
| R4 | distribution | `Archeto/archeto` repo, dual-published release assets plus GHCR images/chart, Homebrew tap plus `tap_migrations`, install.sh, Pages on archeto.dev, cosign docs. |
| R5 | D "install footprint" | Idempotent migrate-to-archeto script (data home, env file, systemd unit, worker/cache dirs, sessions socket) with rollback, docs and tests. |
| R6 | cluster | Archeto chart/controller migration runbook for mesaana (Secrets with Helm ownership, Deployment replace, Lease/Service checks, node agent first). |
| R7 | desktop | Product name Archeto, assets, tray, updater feed; keep the bundle id, keychain service and login-item label. |
| R8 | retirement | Retire the Wardmast-era shims on or after 2027-03-31 and 4+ releases after R5. |

R1 is a deployment prerequisite: it must be released, deployed to the operator's
install and the mesaana node agent upgraded before R2 merges. Verify after the
deploy: `doctor` is clean, a worker spawns, and a mesaana node still joins.

## 3. Permanent-legacy (frozen) list: never rename

These names live in other people's repos, in persisted data, in issued
credentials, or in signed artefacts. Renaming them breaks running workers or
orphans state, so they are decided once and never relitigated (L5, L12). Tests
and any future brand-leak guard allowlist them.

| Name | Where | Why it stays |
|---|---|---|
| The worker contract: the `arb` binary, the `arb done` sentinel, `ARB_*` worker env (`ARB_TOKEN`, `ARB_HOST`, `ARB_WORKSPACE`, `ARB_WORKER_BEAD_ID`, `ARB_GIT_TOKEN`, `ARB_ROLE`, `ARB_SESSION_*`, `ARB_NODE_*`, `ARB_BRIDGE_*`, `ARB_JOIN_*`), `ARBITER_MCP_TOKEN` | `Archeto.Env` moduledoc (`apps/archeto_release_env/lib/archeto/env.ex`); every worker prompt and generated MCP config | A wire contract with the CLI, the MCP server, the Helm chart and install scripts; renaming breaks running workers against an older `arb`. |
| `.arbiter/` dirs in users' repos (`Containerfile`, `screenshots.json`, `INBOX`, `visual-actual/`) and the git-exclude rules for them | `mcp/agent_config.ex`, third-party repos | Committed in repos we do not own; a rename forces a commit in each. |
| `refs/arbiter/{in,snapshot,checkpoint,workers,seed}` and git config `arbiter.readOnly` / `arbiter.mainRepo` / `arbiter.branch` | node bare stores, jails | Internal to node stores; renaming orphans existing stores. |
| `<!-- arbiter:begin/end -->` repo-doc markers | `loop/repo_doc_patch.ex`, inside users' CLAUDE.md/AGENTS.md | Lives in third-party files. |
| The `arbiter-assets` screenshots branch | `assets_branch.ex`, `screenshots/config.ex` | Embedded in old PR bodies as image URLs. |
| The DB file name `arbiter.sqlite3` (and `-wal`/`-shm`) | `config/runtime.exs`, `release_deploy/backup.ex`, `guardrails/scan.ex`, `desktop.yml` | It survived v0.6.0 on purpose; low value to change. |
| `Arbiter.Repo.Migrations.*` module names in existing migrations, and the four `Wardmast.Repo.Migrations.*` (three SQLite ones and the Postgres baseline) | `apps/archeto/priv/repo/migrations/`, `migrations_postgres/` (the rename rules keep their `defmodule` lines) | `schema_migrations` stores only versions; never touch. |
| The desktop bundle id `dev.arbiter.desktop`, keychain service `dev.arbiter.wardmast`, login-item label `dev.arbiter.desktop` | `docs/desktop-shell.md`, `tauri.conf.json`, `shell-core` | Changing them orphans login items and keychain entries. |
| The update-signing key `k1` | pinned in the CLI | Independent of the product name. |
| The k8s namespace `arbiter-workers` and the Tailscale tag `tag:arbiter-node` | cluster, tailnet ACL | A namespace cannot be renamed; the tag lives in the tailnet policy. The chart must not hard-code the namespace. |
| MCP scope-token salt `"arbiter.mcp.scope.v1"` | `mcp.ex` | Changing it invalidates every minted worker token; never shown. |
| Pod-channel CA CN `"arbiter-install-ca"` and `release.cookie` | `pod_channel/cert.ex` | Baked into issued certs. |
| Plan/ticket JSON `kind` `"arbiter.accounts.plan"`; `attachments.source = "arbiter-capture"` | `accounts/census.ex`, `attachments.ex` | Written plan files and rows exist on disk. |
| Container image labels `arbiter.runtime-contract`, `arbiter.cli-set`, `arbiter.cli.<p>.*`, `arbiter.cli-providers`, `arbiter.seed-lock`, `arbiter.base-image`, and the run labels `arbiter.run/node/install` | `node_agent/image_pull.ex`, `worker/image*.ex`, `reaper.ex` | Already-published images carry them forever. Readers also accept `archeto.*` (R1); writers keep `arbiter.*` until a later release decides otherwise. |
| ETS / `persistent_term` names `:arbiter_provider_circuit_breakers`, `:arbiter_quota_budgets`, `:arbiter_github_rate_limit`, `{:arbiter_oauth_usage_cooldown, ...}` | in-memory | Cosmetic; rename opportunistically. |

Shim lifetime for everything that is NOT in this table is the rule in section 1.

## 4. The phased playbook

Principle: ship understanding before changing, and keep each step releasable and
reversible. In 2026-11 the three steps of the Arbiter -> Wardmast rename landed in
about 36 hours (#1385, 11-16 -> #1415, 11-17) and fixes trailed for weeks.

### Phase 0: pre-flight (operator, no code)

- Trademark search of `Archeto` in software classes (USPTO, EUIPO, WIPO; check
  phonetic neighbours). Decide the legal licensor/entity and fill the
  `[LEGAL ENTITY]` slots in PRIVACY.md.
- Handles to reserve: the GitHub org and repo, `Archeto/homebrew-tap`, the GHCR
  namespace (comes with the org), the domain(s), and a CNAME for Pages. Confirm
  `wardmast.dev` ownership, since it is the current k8s label domain.
- Package/CLI collisions: `brew search`, `which archeto`, short-alias
  availability. No Hex or npm reservation is needed (nothing is published).
- Accounts: decide whether to rename the GitHub App `wardmast-bot` and any OAuth
  apps (GitHub/GitLab/Linear/Jira). Keep the Apple bundle id
  `dev.arbiter.desktop`. Confirm the signing key `k1` stays.
- Freeze: drain workers and stop dispatch before any cutover. This repo is
  dogfooded (the coordinator runs `mix phx.server` from the primary checkout with
  `Phoenix.CodeReloader`); renaming app dirs under a live reloader crashes it. Do
  the rename in a worktree, merge, then restart in a controlled window.

### Phase 1: release A "bridge" (R1): understand both names, rename nothing visible

Ships first, so a node, CLI or server on this release can talk to any neighbour.

- `Wardmast.Env`: `ARCHETO_` first, then `WARDMAST_`, `ARB_`, `ARBITER_`. The
  data-home resolver prefers `~/.archeto` when it exists, else `~/.wardmast`,
  else `~/.arbiter`, else `~/.wardmast`; `rel/env.sh.eex` resolves the same chain
  and a test pins the two together.
- Dual-accept on the wire: the node credential header (`x-arbiter-node-credential`
  and `x-archeto-node-credential`, the new one wins), image labels (`archeto.*`
  then `arbiter.*`), release asset names (`arbiter-`, `wardmast-`, `archeto-`
  `<tag>-*`), update-manifest names (`wardmast-`, `archeto-`, `arbiter-`
  `<tag>-update.json`), `<prefix>-<tag>-migrations.txt`, install.sh candidates,
  and the Jira remote-link `globalId` (`arbiter-pr=` and `archeto-pr=`; an
  existing link under either is updated in place).
- `Wardmast.LegacyModuleName` recognises `Arbiter`, `Wardmast` and `Archeto` (and
  their `Web` twins) and rewrites to the namespace the module itself lives in, so
  the R2 rename flips it with no edit. Covers `workflow_module`, the merger
  adapter, merge overrides and the `PublishLedger` term file. No data rewrite yet.
- `ward doctor` gains a `legacy_names` check: leftover env vars, `~/.arbiter`,
  `arbiter` MCP servers in `.mcp.json` / Codex `config.toml`, and
  `mcp__arbiter__*` entries in `.claude` allowlists. It only ever warns.
- Deliberately NOT in R1: no writer changes. Labels, assets, manifests, headers
  and the `globalId` are still published/sent under their current names; only the
  readers are widened. Run labels (`arbiter.run/node/install`) are not
  dual-read yet: the reaper must learn both before any writer flips.
- **Rollback:** a normal `ward server rollback`. Nothing is renamed, so the data
  format is unchanged.

### Phase 2: release B "internals" (R2): modules, apps, release name

- Run the rehearsed script (`scripts/rename/rehearse.sh Archeto`): umbrella dirs,
  OTP apps, modules, `:otp_app`, aliases, release name. Keep user-facing values on
  the old names so units, data home and CLI are untouched.
- Ship a `bin/wardmast` shim -> `bin/archeto`. v0.4.0 broke here: the controller
  image `ENTRYPOINT` pointed at `/opt/arbiter/bin/wardmast` while the tarball
  root was `/opt/wardmast` (#1397). Verify every consumer of the tarball root:
  Containerfile, `rel/overlays`, node-agent upgrade, `join_script.sh.eex`,
  `self_deploy`.
- Rewrite stored data: workflow/merger module strings and the PublishLedger
  (compat landed in R1, backfill here). Audit the
  `Ash.Helpers.non_executable_binary_to_term` readers
  (`tasks/workspace.ex`, `accounts/provider_credential.ex`,
  `provider_account_migration_backup.ex`, `vault/rotation.ex`) for stored module
  atoms (risk R-ETF).
- **Rollback:** `ward server rollback` to A (SelfDeploy backup). A and B share the
  DB schema, so this is clean. Do not run phase 2 and phase 4 in the same release.

#### What R2 did

- **The script.** `scripts/rename/rehearse.sh` drives `scripts/rename/rename.pl`
  over the rule table `scripts/rename/rules.tsv`: path moves, content rules,
  `exclude` / `opaque` (binaries: moved, never rewritten) / `keepline` rows, an
  a/an fixer and a fallout report (`--report FILE`). The commit "rename the
  internals Wardmast -> Archeto (output of scripts/rename/rehearse.sh)" is its
  output and nothing else; `rehearse.sh --check` on the result finds nothing,
  and `Archeto.RenameGuardTest` fails the suite if that changes. `rename.pl`
  loads no module but `strict` and `warnings`, so it runs on a bare perl
  (Fedora's `perl-interpreter`, without `perl-FindBin` or `perl-Getopt-Long`);
  the guard test runs it with every other module refused.
- **What the rules leave alone, on purpose:** the excluded files (this plan,
  the legal files, `mix.lock`, the rename tool, the release shim and its test,
  `scripts/migrate-from-arbiter.sh`); the `defmodule` lines of existing
  migrations; and every operator-visible name, which no rule matches: the CLI
  `ward`, the MCP server name `wardmast`, `~/.wardmast`, `wardmast.service`,
  `wardmast.env` and `WARDMAST_*`, UI copy and brand assets, the
  `wardmast-node` chart and `wardmast-controller` image, the update feed repo,
  tracker ownership markers. A line that must keep an old identifier carries a
  `rename:keep` marker; the guard test allowlists the files that use one.
- **Hand fixes on top of the script**, each its own commit: two test fixtures
  that named the old lib dir and release in bare strings (rules leave bare
  strings alone), and the 31 alias groups credo's AliasOrder flagged once
  `Archeto.*` sorted before `Ash.*` / `Exqlite.*` / `Phoenix.*`.
- **The node keeps its name.** `rel/env.sh.eex` pins `RELEASE_NODE` to
  `wardmast@127.0.0.1`, so an `rpc` from either side of a deploy or rollback,
  through either start script, `ward doctor`'s epmd check and an operator's own
  pin all keep naming the running node. It follows the release name in R5.
- **`bin/wardmast`** (`rel/overlays/bin/wardmast`) execs `bin/archeto` with the
  same arguments, rewriting a leading `Wardmast.` / `WardmastWeb.` namespace in
  an `eval` / `rpc` expression. The units, plists, the node unit and the desktop
  bundle keep exec'ing `current/bin/wardmast` until R5 / R7.
- **`Archeto.ReleaseBin`** finds a release's start script (and its namespace) on
  either side of the rename; every consumer below asks it, so an R2 CLI, server
  or node handles an R1 release (a rollback, a `--local` build, a desktop bundle
  or a node that has not upgraded yet).
- **Stored data.** The `backfill_archeto_module_names` migration (the first in
  `migrations_common/`: portable, data-only, `down` writes the Wardmast spelling
  back) rewrites `workflow_machine_states.workflow_module` and the module keys of
  `issues.merge_watch` and `issues.review_gate_state["merge_opts"]`. Paper-trail
  `*_versions` rows are history and stay. `PublishLedger.migrate_names/1` rewrites
  the ledger file on every primary boot (`Boot.ConfigMigrator`), and its reader
  now rewrites legacy atoms before every decode (R1's only did when the decode
  failed, so a stale atom got through). R-ETF: the four AshCloak readers decode
  string maps or a string, no module atoms, so nothing to backfill there.

#### The tarball-root / entrypoint consumers (the #1397 audit)

The published asset is flat (`tar -czf … -C _build/prod/rel/archeto .`); a tree
the primary packs, and the controller image's build context in release CI, have
one root named after the release; an R1 release has root `wardmast/` and
`bin/wardmast`.

| Consumer | Before R2 | Now |
|---|---|---|
| Controller image on the primary (`Pipeline.publish_controller/2`) | ENTRYPOINT `/opt/<archive root>/bin/<script>`, assumed | Root and script read from the tarball (`Pipeline.release_layout/1`): a flat one is ADDed into `/opt/archeto/`, a rooted one into `/opt/`; no start script, no build. The flat retained asset never matched the old constant. |
| Release CI (`mix archeto.containerfile controller`) | rooted `archeto/` build context | unchanged default layout |
| `rel/overlays/bin/wardmast`, `bin/arbiter` | `bin/arbiter` execs `bin/wardmast` | `bin/wardmast` is the shim; the chain still works |
| `rel/overlays/share/arbiter-node` (unit, wrapper) | ExecStart `current/bin/wardmast`; the pre-start rollback checked the new name only | ExecStart unchanged (shim); rollback accepts either script or `bin/arbiter` |
| `NodeAgent.Upgrade` | `bin/archeto` in the unpacked root | either script under any single root |
| `Nodes.Agent.artifact` | `current` has `bin/archeto` | either script |
| `join_script.sh.eex` | `$stage/archeto/bin/archeto` | either script under any single root; it also restarted `wardmast-node.service`, a unit nothing installs (since #1415), now `arbiter-node.service` |
| `arb server deploy` (`--local` check, backup), `arb server db import`, the app-update bundle, `arb restart`'s classifier | `bin/archeto` | `Archeto.ReleaseBin` (and the release's own namespace for the evals) |
| `SelfDeploy` | unit names and `arb server deploy`; no start-script path | nothing to change |
| systemd unit / launchd plist (`install service`), desktop bundle | `current/bin/wardmast`, `release/bin/wardmast` | unchanged: the shim (R5 / R7) |

#### Deploying R2

- The migration is data-only and R1 reads both spellings, so going back to R1
  is `arb server deploy --version <R1> --force`. A failed R2 deploy restores the
  pre-deploy backup (SQLite); on Postgres there is no backup, and
  `--allow-cross-migration-rollback` is safe for this migration.
- The dogfooded primary must not pull R2 under a running code reloader (L11):
  turn off `merge.auto_sync_primary` for the window, stop the server, pull,
  rebuild. Ignored files under the old `apps/wardmast*` dirs (`_build` leftovers,
  `priv/capture/node_modules`, built assets) stay behind: rebuild them under
  `apps/archeto*` (`npm ci` in `apps/archeto/priv/capture`, `mix assets.build`).
- Out of tree in lockstep: an extension repo built against `:wardmast` /
  `Wardmast.*` (the Pro extension) and any `config :wardmast, ...` in operator
  config must move to `:archeto` / `Archeto.*`. The coordinator's built-in
  pre-push recipe runs `cd apps/wardmast && mix test ...` until the server runs R2.

### Phase 3: release C "surface" (R3): CLI, MCP, brand, assets

#### What R3 did

- **CLI.** The escript is `archeto`; `ato` is the short alias (a symlink, so a
  `ato` run is an `archeto` run). Both are installed everywhere the CLI is:
  `install.sh`, the release asset, the Homebrew formula (`archeto.rb`), `archeto
  install-cli`, and `archeto self-update`. `ward` and `wm` are shell shims that
  print a one-line stderr notice and exec `archeto`; they stay through the shim
  window (R8 removes them). `arb` stays the frozen worker-contract binary (a
  shim without a notice, so worker output is unchanged). `self-update` defers
  replacing a shim the running escript is executing from (#1433) and lands it
  on the next invocation.
- **Assets.** The release publishes `archeto` (+ `.sha256`) and legacy-named
  copies `ward` and `arb`, so an old self-updater can cross. Readers try
  `archeto`, then `ward`, then `arb`. The server's CLI launcher in the tarball
  is `bin/archeto-cli` (`bin/archeto` is the release start script); `bin/ward`
  and `bin/wm` stay as shims that forward to it.
- **MCP.** `Archeto.MCP.server_name/0` defaults to `archeto` and every
  `agent_config` writer (Claude, Codex, Gemini, Grok, Qwen) uses it. `archeto
  install mcp --migrate [--from wardmast] [--to archeto] [--dry-run]
  [--project-dir DIR]` rewrites `.mcp.json`, Codex `config.toml` tables and the
  `.claude/settings*.json` allowlists (`mcp__<from>__*`); it is idempotent and
  `--from` is the rollback. `archeto doctor` lists leftover `wardmast`/`arbiter`
  names. Existing coordinator sessions must be restarted after the migrate.
- **Copy.** `scripts/rename/rehearse.sh --surface` applies
  `scripts/rename/surface.tsv` (display strings, `ward <verb>` command lines,
  a/an fixes) to the UI, CLI help, docs and README. What stays Wardmast is in
  the table: the legacy allowlist (shims, migrations, release plumbing, `.github`,
  `charts`, `site`, `desktop`, the desktop artifact names until R7), and strings
  that other people's repos or trackers carry (ownership markers, merge-train
  commit text, repo-doc markers, tracker comments). The guard is
  `apps/archeto/test/archeto/surface_guard_test.exs`: a new `Wardmast` display
  string outside the allowlist fails it.
- **Brand.** Rename only: `[/]` geometry and colours unchanged, files
  `wardmast-*` -> `archeto-*`, wordmark text `archeto`. (Superseded by the
  copper reskin, which replaced `[/]` with the copper A mark and retired
  `scripts/gen_brand_icons.exs`; the mark's geometry now lives in
  `priv/static/brand/*.svg` and `ArchetoWeb.CoreComponents.Brandmark`, and
  `priv/static/brand/README.md` says how the PNGs were made.)
- **Not in R3** (still to do): the Jira `archeto-pr=` write spelling, asset
  manifests under both names, GHCR/chart, the Pages site and CNAME (R4); the
  install footprint (R5); the desktop shell (R7, below).

#### What R4 did (distribution)

The operator-side steps (repo transfer, tap repo, DNS, GHCR permissions) are in the
ticket's deployment notes; what the code and CI now do:

- **Repo slug.** The update-check, the in-app updater feed, `Version.doc_url`, the unit
  files' `Documentation=`, `install.sh`, the Homebrew templates and the Pages site all
  default to `Archeto/archeto`. A build stamped before the transfer keeps its stamped
  `Wardmast/wardmast`, which GitHub redirects. Never create a `wardmast` repo under the
  old org: that breaks the redirects.
- **Assets.** Every build job writes `archeto-<tag>-*` and then `arbiter-<tag>-*` copies
  (`scripts/release-legacy-names.sh`; FIPS gets a `wardmast-` twin, the update manifest
  both `wardmast-` and `arbiter-`). Readers (`install.sh`, `server deploy`, `UpdateCheck`,
  the app updater) try `archeto-` first and fall back, so they also read a pre-rename
  release. The signed update manifest names the `archeto-` tarballs. The CLI assets
  `archeto` / `ward` / `arb` were already published together (R3).
- **Signatures.** Releases cut before the transfer were signed by the workflow of
  `Wardmast/wardmast`; `Signature.identity_regexp/1` and `install.sh` accept that
  identity for the project's own repo, and for no fork.
- **GHCR and chart.** `scripts/release-ghcr-names.sh` is the one source of names:
  `ghcr.io/archeto/archeto-{controller,worker-base}` and `charts/archeto-node` (the chart
  directory is `charts/archeto-node`; object names inside it stay `wardmast-*`; see "What R6 did").
  The legacy `ghcr.io/wardmast/wardmast-*` images and the `wardmast-node` chart are copied
  by digest / re-packaged (`scripts/stage-legacy-chart.sh`) when `LEGACY_GHCR_TOKEN`
  is configured.
- **Homebrew.** `Archeto/homebrew-tap` gets the cask `archeto-desktop` and the formula
  `archeto`; `packaging/homebrew/old-tap/tap_migrations.json` is the patch for the old tap.
- **Pages.** `site/site.json` has `cname: archeto.dev`. Nothing links to, redirects from or
  serves a CNAME for `wardmast.dev`, which lapses (operator, 2026-12-18);
  `Archeto.DistributionGuardTest` fails on a stray old slug, registry or URL.
- **k8s label domain.** Pods the controller creates carry `archeto.dev/{install,node,run,task}`
  and the `events` / `channel` annotations **and** the `wardmast.dev/*` twins
  (`Archeto.NodeAgent.K8s.Labels`). Reads prefer `archeto.dev` and fall back, so a pod made
  before the upgrade is adopted and swept. The informer and spread selectors stay on the
  `wardmast.dev` keys because only those are on pods of both generations and a selector
  cannot OR two keys; R8 drops the legacy writes and flips the selectors. The
  `wardmast.dev/*` strings are label keys, not URLs, so the domain lapsing does not touch them.


- CLI `archeto` (plus an optional short alias); `ward` becomes the deprecation
  shim; `arb` stays only as the worker-contract binary. Ship the shim chain via
  `self_update`, but defer overwriting the running escript (#1433: the shim
  overwrote the running `arb` and crashed `server deploy`).
- MCP server name -> `archeto`. The server cannot shim it (it is a client-side
  config key). Provide `archeto install mcp --migrate`: rewrite `.mcp.json`,
  Codex `config.toml`, and `mcp__wardmast__*` allowlists in the operator's and
  coordinator's `.claude` settings; the doctor audit prints leftovers. Existing
  coordinator sessions must be restarted; workers get fresh generated configs.
- UI copy, brandmark, favicon, brand assets (`gen_brand_icons.exs`), docs and
  README via the script.
- Flip the Jira write spelling to `archeto-pr=`; dual-publish assets and update
  manifests (`archeto-<tag>-*` and the legacy names), the CLI assets, and GHCR
  images/chart under both names for the shim window; new Homebrew cask/formula
  plus `tap_migrations.json`; install.sh; the Pages site (new CNAME).
- Repo/org rename on GitHub (redirects cover git/API/web; fix Pages, GHCR, cosign
  verification docs, `uses:` refs, the App slug).
- Desktop: product name, assets, tray, `Wardmast.app` -> `Archeto.app`; keep the
  bundle id, keychain service and login-item label.
- **Rollback:** the `ward` shim stays, so old scripts work; the repo rename can be
  reverted; asset dual-publishing means an old server can still self-update;
  MCP-config rollback is re-running the migrate command with `--from`.

### Phase 4: release D "install footprint" (R5)

A parametrised copy of `scripts/migrate-from-arbiter.sh` (`migrate-to.sh
Archeto`). Idempotent; refuses while a server is running. In order:

1. Stop the unit; refuse if the pid file names a live server; refuse if both
   homes are real directories.
2. Move the data home -> `~/.archeto`; leave `~/.wardmast` as a symlink; repoint
   `current` and the logs.
3. Env file `wardmast.env` -> `archeto.env` (mode 0600, keep `.pre-migrate`);
   rewrite keys to `ARCHETO_*` (never the worker contract); do not touch
   `*_CLOAK_KEY` values.
4. Systemd: transform the existing unit/drop-ins (so local tuning survives; #1421
   fixed `%h` paths and `EnvironmentFile=` checks), park the old ones as
   `*.pre-archeto`; logrotate; the launchd label (keep the service user
   `_wardmast` if its directory exists).
5. Worker/cache dirs: move `~/.cache/arbiter/worker-*` (they hold provider
   logins) and the dev roots; fall back by legacy path as #1804 did.
6. Sessions units and the `XDG_RUNTIME_DIR/arbiter` socket.
7. Cluster (mesaana): follow `--helm-notes`: copy credential Secrets with Helm
   ownership metadata, delete the old Deployment (immutable selector), `helm
   upgrade` to the new chart, verify the controller joins and the Lease/Service
   are right. The namespace and `tag:arbiter-node` stay. Upgrade the node agent
   first (R1 accepts both headers).
8. Start; `archeto doctor`; verify MCP, a dispatch smoke test, a node join.

Also undo what R2 kept for continuity: un-pin `RELEASE_NODE` (`rel/env.sh.eex`)
together with `ward doctor`'s epmd node name, and point the systemd unit, the
launchd plist and the node unit at `current/bin/archeto`.

The test plan must cover what followed the first install migration: data-home
split-brain between server, CLI and the installed unit (#1640, #1643, #1645); the
operator socket created under `~/.wardmast/run` instead of the configured home
(#1515); the macOS LogRotator watching the wrong log path (#1603); `server
doctor` hints and the HTML-escape/systemctl-on-macOS bugs (#1516); `install
service` hint still saying `arb` (#1774).

**Rollback:** the script's documented sequence: remove the symlink, move the home
back, repoint `current`, restore `*.pre-archeto` units and the `.pre-migrate`
env, rename logs. The DB is untouched, so it is a pure path move.

#### What R7 did (desktop)

- **Name.** `productName` / window title `Archeto` (so `Archeto.app`, `/usr/lib/Archeto`),
  the Cargo package and shell binary `archeto-desktop`, tray, status page, autostart
  `Name=`, keychain item display label. Installers are `Archeto-<version>-*`
  (`.dmg` / `.deb` / `.AppImage` + `.sha256`).
- **Frozen, asserted by `Archeto.DesktopRenameTest`:** bundle id `dev.arbiter.desktop`,
  keychain service `dev.arbiter.wardmast`, login-item label `dev.arbiter.desktop`.
  Existing installs keep their login item and keychain entries.
- **Left for R5 (install footprint):** data home (`~/.wardmast`,
  `~/Library/Application Support/Wardmast`), `WARDMAST_*` env, `wardmast.service` /
  `.pid` / `.env`, and the shell still starts `bin/wardmast` (the shim, until R8).
- **Updater feed / dual-publish.** Every installer is also published as a byte-identical
  `Wardmast-<version>-*` twin (`scripts/release-desktop-legacy-names.sh`, run by the three
  desktop jobs of `release.yml`; `.sha256` rewritten). `install.sh` tries `Archeto-` then
  `Wardmast-` (so it also reads a pre-rename release); the Homebrew renderer and the
  download page (`site.json` `asset_prefix`) take `Archeto-`. The in-app updater reads the
  tarball and signed manifest, already dual-published by R4. The `.deb` is the `archeto`
  package with `Conflicts` / `Replaces: wardmast`; its `postinst` links
  `/usr/bin/wardmast-desktop` to `archeto-desktop` (`postrm` removes it, both until R8) so
  an old autostart `Exec=` still launches, and the app re-points it once Archeto is opened;
  `install.sh` installs
  `Archeto.AppImage` and turns an existing `~/.local/bin/Wardmast.AppImage` into a symlink
  to it, so an old autostart entry still launches (the app re-points it on that first start).
  macOS: the login-item plist keeps naming `Wardmast.app` until Archeto is opened once, so
  remove the old app and open Archeto after upgrading (a Homebrew cask upgrade removes
  `Wardmast.app` and otherwise leaves the plist pointing at a missing binary).
- **R8** drops the `Wardmast-` twins and the `install.sh` fallback.

#### What R5 did

The script is `scripts/migrate-to-archeto.sh` (`--dry-run`, `--rollback`); its
`FROM`/`TO`/`OLDER` lines are the parameters. The runbook, with the
by-hand rollback, is `docs/migrate-to-archeto.md`. Tests:
`ArchetoCli.Scripts.MigrateToArchetoTest` (fresh run, re-run, half-done run,
refusals, rollback to the byte, env-key rewrite with untouched cloak lines, the
split-brain check). Decisions that differ from the playbook above:

- **The script does not stop the unit.** It refuses while one runs (step 1); the
  operator stops it, takes the DB snapshot and starts the new unit afterwards.
- **One release, both footprints.** The R5 CLI and server pick the names per
  host: the generation whose unit or plist is installed (`archeto.service` /
  `com.archeto.server`, else `wardmast.service` / `com.wardmast.server`, else
  Archeto), and for files the new name if it exists, else the old one
  (`Archeto.Footprint`: env file, server log, checkout env file, recorded
  checkout, provider login dirs). So the release deploys before the move and
  keeps working after a rollback. A fresh host gets `~/.archeto`
  (`Archeto.Env.default_data_home/1`, `rel/env.sh.eex`, `scripts/install.sh`),
  `archeto.service`, `archeto.env` and, for a LaunchDaemon, `_archeto` unless a
  `_wardmast` home exists.
- **Step 5:** the provider logins (`~/.cache/arbiter/worker-*`) move to
  `~/.cache/archeto/` with a relative symlink at each old path, and only while
  no `arb-run-*` scope is active. The dev roots, `~/.cache/arbiter/scratch` and
  the jail caches do not move: live git worktrees and running workers name
  them. The agy HOME link farm treats both generations' roots as boundaries,
  because the old one is now a link into the new one.
- **Step 6:** `$XDG_RUNTIME_DIR/arbiter` (session tmux sockets) and the
  `wardmast-session-*` scope prefix stay: live sessions are found by them. The
  operator socket stays in `/run/user/<uid>/arbiter` on a host with a
  per-user runtime dir; elsewhere it is under `<data-home>/run` and moves with
  the home. The one thing a running session depends on is its heartbeat
  file, named after the data-home path: the script hard-links the new name to
  the old file.
- **Also frozen:** `wardmast.pid`, `release.cookie`, the `wardmast-deploy-*`
  transient unit names, and the cloak-key variable names (read as
  `WARDMAST_CLOAK_KEY*` until R8).
- **Continuity undone:** `RELEASE_NODE` defaults to `<release>@127.0.0.1`
  (`archeto@127.0.0.1`) and `doctor` finds either node name in epmd. Units,
  plists and the node unit written by R5 exec `current/bin/archeto`; a host
  that has not been moved, and an existing node, keep `bin/wardmast`, which
  stays until R8.
- **The fixes that followed the last migration:**
  - The data-home split brain (#1640/#1643/#1645): `doctor` reads the pin in
    the server's own order (`ARCHETO_` -> `WARDMAST_` -> `ARB_` -> `ARBITER_`,
    empty is unset), applies drop-ins and `%h`, and fails on any disagreement.
    The same directory through the `~/.wardmast` symlink only warns.
  - The operator socket's fallback dir (#1515) and the LogRotator path (#1603)
    follow the resolved data home and `Footprint.server_log/1`.
  - The restart and unit hints (#1516, #1774) name the installed generation's
    unit or label and `archeto install service`.
  - The worker jail masks every env file of either generation and the migrate
    backups (`Footprint.env_files/1`).

#### What R6 did (cluster)

The runbook is `docs/migrate-to-archeto-cluster.md`; the pin is
`HelmChartMigrationTest` (`apps/archeto/test/archeto/node_agent/k8s/helm_chart_migration_test.exs`).
It differs from the playbook step 7 above because nothing needed to move:

- **No `--helm-notes` flag was built.** The Archeto chart renders the same (kind, name)
  set as the Wardmast chart (every object stays `wardmast-*`, as the R4 section says), so
  mesaana moved with one `helm upgrade` of the same release (rev 122 -> 123, v0.6.69):
  no Secret copy, no Deployment replace. Rollback is `helm rollback mesaana 122`.
- **`--reset-then-reuse-values` keeps the old `image.repository`**, so the upgrade must
  set `image.repository=ghcr.io/archeto/archeto-controller` and `image.tag` explicitly.
- **The Secret-ownership / Deployment-delete / Lease-Service steps** are kept in the
  runbook as the fallback for an install whose `helm template` diff is not empty, and as
  the list of what a later rename of object names needs.
- **Chart:** only `Chart.yaml` text changed. The `part-of: wardmast` label and the
  Deployment selector are unchanged, so the old release's objects stay readable.
  The namespace `arbiter-workers` and `tag:arbiter-node` stay.

### Phase 5: cleanup (R8, dated)

Remove the shims on their published dates: the env fallback chain, `bin/wardmast`
(and the old script name in `Archeto.ReleaseBin`, the join script and the node
wrapper), the old CLI shim, dual-published assets and manifests, the `Arbiter`/`Wardmast`
entries of `LegacyModuleName`, the old asset lookups, the dual node-credential
header, the dual image-label and `globalId` readers, and the migrate script.
Retirement tickets carry the date (on or after 2027-03-31 and 4+ releases after
R5). Do not let them age as "one-release" for 7+ releases again.

## 5. Lessons applied (from the Arbiter -> Wardmast rename)

Repeat: one idempotent migrate script with preconditions and a documented
rollback (L1); compat shims at every boundary (L2); ship in steps and keep data
format changes out of the module rename (L3); tests that pin the compat (L4);
wire contracts stay frozen and written down (L5).

Avoid: a 3,477-file mechanical PR with no rehearsal (L6); renaming into the brand
again (L7: prefer neutral names or values that live in one place); half-renames
that look finished (L8: this file's section 3 is the answer); "one-release" shims
with no end date (L9); prose, UI copy and a/an missed by `s/Arbiter/Wardmast/`
(L10: use a rule table and a guard test); renaming a running dogfooded
coordinator in place (L11); renaming where users cannot follow (L12).
