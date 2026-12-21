# Story-Level Planning Support: Reference Mounts, Epic Story Context, Command-Verified Acceptance, and Epic Pair Sessions

**Task:** `bd-miu8dy` (#1968) · **Proposals covered:** `bd-6hu632` (#1788), `bd-2jtoqw` (#1789), `bd-mag0uy` (#1790), `bd-3u5jb2` (#1791) · **Status:** Proposed Design

---

## 1. Executive Summary & Design Goals

Four related proposals (`#1788`–`#1791`) describe a single workflow for planning-heavy, multi-ticket stories: reading sibling/spec repositories without copying excerpts into prompts, binding an epic to a living planning folder in git, verifying acceptance items by running deterministic commands rather than relying on LLM diff inspection alone, and running interactive planning pair sessions at the epic level.

This document specifies one coherent architecture across all four proposals under four constraints:

1. **One shared read-only mount primitive.** `#1788`, `#1789`, and `#1791` all share a single `ReferenceMounts` mechanism across host/bwrap, local podman, remote machine podman, and Kubernetes cluster pods on `mesaana` (cluster-only is the default placement).
2. **Defense-in-depth write isolation and push identity.** Reference mounts are kernel-enforced read-only in every jailed/containerized placement, and epic pair sessions push only through the server's `HostCredential` path with branch-protection checks and path confinement — keeping workers and interactive sessions free of forge push tokens.
3. **Generic, methodology-neutral.** No field, prompt, or check hardcodes a specific planning folder layout, filename convention, or test-first ceremony.
4. **Zero-cost default.** Workspaces and tickets that do not set `reference_repos`, `story_context`, `acceptance_checks`, or `acceptance_checks_path` behave identically to today.

---

## 2. Shared Primitive: Read-Only Reference Mounts (`#1788`, `#1789`, `#1791`)

### 2.1 Unification across the three features

A single internal descriptor — `Archeto.Worker.ReferenceMount` — serves all three callers:

| Caller | Source | What becomes a reference mount | Prompt contract |
|---|---|---|---|
| `#1788` `reference_repos` | Ticket + inherited epic `reference_repos` | `{repo, ref}` at resolved commit SHA | Listed with repo key, ref, SHA, and read-only path |
| `#1789` `story_context` | Ancestor `:epic` `story_context` `{repo, ref, path}` | `{repo, ref}` restricted to `subpath: path` at resolved commit SHA | Listed first with instruction to read the folder in full before starting |
| `#1791` epic `pair_open` | Epic `reference_repos` (or workspace's other `repo_paths` repos if unset) | Code repos mounted read-only beside the story-branch worktree | Listed as read-only code references beside the story checkout |

Descriptor shape:

```elixir
%Archeto.Worker.ReferenceMount{
  name: String.t(),          # deterministic slug, unique per run (e.g. "0-specs", "1-client")
  repo: String.t(),          # workspace `repo_paths` key
  ref: String.t(),           # requested ref (e.g. "origin/main", "story/auth-v2")
  sha: String.t(),           # 40/64-char immutable commit SHA resolved on primary
  subpath: String.t() | nil, # optional repo-relative subdir (used by `story_context`)
  mount_path: String.t(),    # container/host path visible to the agent and in prompts
  source: :ticket | :epic | :story_context | :epic_pair,
  read_first?: boolean()
}
```

Edge cases handled uniformly during resolution (`Archeto.Worker.ReferenceMounts.resolve/3`):

- **Child `repo` equals `story_context.repo`:** Valid (for example, a planning folder on branch `story/foo` inside the same repository whose `main` branch holds code). The planning folder is still mounted read-only at its separate `mount_path` beside the ticket's code worktree.
- **Duplicate `(repo, ref, subpath)`:** Deduplicated; `story_context` merges `read_first?: true`.
- **Same `repo` in epic and child `reference_repos`:** Child's `{repo, ref}` overrides epic's entry for that `repo` key.
- **Conflicting `ref`s on the same ticket:** Allowed if distinct entries target different refs (disambiguated by index prefix `<idx>-<repo>` in `mount_path`).

### 2.2 Ref fetching, SHA pinning, and failure modes

Resolution runs **only on the primary** before placement or container launch:

1. **Key validation:** Every `repo` key must resolve via `Archeto.Worker.Dispatch.resolve_repo_path/2` (`apps/archeto/lib/archeto/worker/dispatch.ex:4622`) against the workspace's `repo_paths`. An unknown key or missing local repo refuses dispatch (`{:error, {:reference_repo_unknown, repo}}`) — never silently dropped.
2. **Fetch & resolve:** Using `Archeto.Nodes.Checkout.Git` (safe git flags `core.hooksPath=/dev/null`, `core.fsmonitor=false`), primary fetches the requested ref from `origin` (for `origin/<branch>` or bare `<branch>` names; literal SHAs/tags are verified locally and fetched if missing) and resolves `<ref>^{commit}` via `git rev-parse --verify`.
3. **Subpath check (`story_context`):** Verify `<sha>:<path>` exists in the tree (`git cat-file -e`) and contains no `..`, leading `/`, or NUL byte. Missing ref or missing folder refuses dispatch before slot/run start (`pre_agent_failure` category, no attempt spent).
4. **SHA pinning across rounds and resumes:**
   - At initial implementer dispatch, resolved entries are stored on `Archeto.Workers.Run.reference_refs` (`apps/archeto/lib/archeto/workers/run.ex`) and copied into `Issue.review_gate_state` (`apps/archeto/lib/archeto/tasks/issue.ex:1578`).
   - `ReviewGate` reviewers (`apps/archeto/lib/archeto/worker/review_gate.ex:3472`), fix rounds, and `Dispatch.resume/2` **never re-fetch the moving `ref`** — they pass the already-pinned `sha`s directly to `ReferenceMounts.materialize/2`, guaranteeing the reviewer judges the diff against the exact reference state the implementer saw.
   - A brand-new manual/fresh implementer dispatch re-resolves `ref` to pick up intentional updates.

### 2.3 Materialization format: `git archive` snapshots vs. worktrees

Reference mounts are materialized as **extracted `git archive` file trees** (via `git archive --format=tar <sha> [-- <subpath>]`) rather than linked git worktrees or `PrivateClone` directories:

- **No `.git` metadata inside the mount:** Eliminates `.git/hooks`, `.git/config`, `commondir`, and `objects/info/alternates` tampering vectors completely without needing nested read-only sub-mounts on every reference repo.
- **Minimal wire transfer for `story_context`:** Passing `-- <subpath>` to `git archive` transfers only the planning folder (kilobytes) instead of an entire repository into cluster pods.
- **Uniform across all placements:** Cluster pods (`mesaana`) have no shared host git object store; tar streaming works identically on primary disk, machine nodes, and K8s pods.
- *Trade-off:* `git log` / `git blame` are unavailable inside a reference mount. If a future workflow genuinely needs reference commit history, an explicit opt-in shallow `PrivateClone.create_review`-style mount can be added without changing the data model.

### 2.4 Mount paths and path transparency

Mounts sit under the worktree root in a dedicated `_refs/` namespace:

```
<Paths.worktree_root()>/ _refs / <scope_id> / <idx>-<sanitized_repo> [/ <subpath>]
```

where `<scope_id>` is `run_id` (for worker/reviewer runs) or `pair-<session_id>` (for epic pair sessions).

Why `<worktree_root>/_refs/...`:

1. **Path transparency:** Primary and containers share the exact same absolute `mount_path`, matching how `worktree`, `home`, and `config_dir` work in `ContainerSpawn` (`apps/archeto/lib/archeto/worker/container_spawn.ex`) and `PodSpec` (`apps/archeto/lib/archeto/node_agent/k8s/pod_spec.ex`).
2. **Avoids `PodSpec.@reserved`:** `PodSpec` reserves `/arb`, `/run/arb`, `/etc/arb`, `/opt/arbiter`, `/proc`, `/sys`, `/dev`, `/etc`, `/run/arbiter` (`pod_spec.ex:121`). Paths under `<worktree_root>/_refs/...` pass `PodSpec.reserved?/1` cleanly and sit outside `<worktree>`, `<worktree>/.git`, and `config_home`.
3. **Safe with `WorktreeSweeper`:** `Worktree.orphaned_leaves/2` (`apps/archeto/lib/archeto/worker/worktree_sweeper.ex:14`) ignores directories without a `.git` file, so `_refs/` is never misclassified as a dead worktree.

### 2.5 Per-placement mechanics, write-jail enforcement, and cleanup

#### Placement 1: Host & bubblewrap (`Archeto.Worker.Jail`)

- **Provisioning:** Primary extracts `git archive <sha> [-- <subpath>]` into `mount_path`, rejects non-regular/non-dir entries (symlinks pointing outside `mount_path` or device nodes), and sets permissions to `0444` (files) / `0555` (dirs).
- **Write jail:**
  - For jailed host runs (`Archeto.Agents.Gemini` and `Codex` reviewer via `Archeto.Worker.Jail.wrap/2`, `apps/archeto/lib/archeto/worker/jail.ex:25`), `mount_path` is passed in `:readonly_paths`, emitting `--ro-bind <mount_path> <mount_path>` **after** all writable binds (so even `sandbox.writable_paths` cannot re-open it). Kernel enforces `EROFS`.
  - For unjailed host runs (`Archeto.Agents.Claude` on `:bwrap` backend, which does not call `Jail.wrap/2` per `jail.ex:140`, and `Codex` in `:bypass`), enforcement relies on `0444`/`0555` permissions plus tool-layer deny rules (`Edit(//<mount_path>/**)` in `Claude.Security`). As documented in `docs/worker-security.md`, a determined shell subprocess running unjailed on the host as the same UID can `chmod`; operators needing kernel write confinement use `podman` or cluster placement.
- **Cleanup:** Removed (`chmod -R u+w` then `File.rm_rf!`) when the run finishes / `ReviewGate.release_review_checkout/1` / `CleanupWorktree` runs, plus an age-gated `ReferenceMounts.sweep/2` hook in `WorktreeSweeper` for crash leftovers.

#### Placement 2: Local Podman (`Archeto.Worker.Container`, `ContainerSpawn`)

- **Provisioning:** Primary extracts the `0444`/`0555` archive to `<worktree_root>/_refs/<run_id>/<idx>-<repo>` (or `<run_tmp>/refs/...` mapped via `mount_map` — using `<worktree_root>/_refs/...` keeps `mount_path` identical without remapping).
- **Write jail:** `ContainerSpawn` (`apps/archeto/lib/archeto/worker/container_spawn.ex:438`, `:readonly_paths`) appends each `mount_path` to `Container` `:readonly_paths`. `Container.argv/2` (`apps/archeto/lib/archeto/worker/container.ex:229`) runs with `--read-only`, `--cap-drop=all`, `no-new-privileges`, and binds each reference path `:ro` (`mount_map` preserves path transparency). Kernel enforces `EROFS`.
- **Cleanup:** Torn down alongside `Container.teardown/1` and `ContainerSpawn`'s temp/worktree cleanup.

#### Placement 3: Remote Machine Podman (`NodeAgent.Backend.Podman`, `RunSpec`) & Cluster Pods on `mesaana` (`NodeAgent.Backend.K8s`, `PodSpec`, `BootBundle`, `PodPlug`)

Cluster-only (`Backend.K8s`) is the default placement, and pods on `mesaana` have no access to primary disk or a shared git object store:

1. **`RunSpec` extension (`apps/archeto/lib/archeto/node_agent/run_spec.ex`):**
   - Add `"reference"` to `@mount_kinds` (and `@mount_fields`: `"reference" => [:kind, :name, :path, :sha, :subpath]`).
   - Validation (`RunSpec.validate/1` + `PodSpec.mount/1`): `name` matches `@cli_name_re`, `path` passes `path/1` + `reserved?/1` + `clear_of_git/2` + `clear_of_config_home/2`, `sha` matches `40..64` hex, optional `subpath` has no `..` or leading `/`, total reference mounts capped (e.g. max 16 per run).
   - `RunSpec` continues to forbid host paths from dictating node storage: `"path"` is the container-side path; the node/pod resolves backing storage under its own volume/run root.
2. **`BootBundle` manifest (`apps/archeto/lib/archeto/node_agent/pod_channel/boot_bundle.ex`):**
   - Do **not** embed repo tarballs in `BootBundle` itself: `BootBundle` unpacks into the 64 MiB memory-backed `run` `emptyDir` (`pod_spec.ex:1159`).
   - Instead, `manifest.json` records `"references": [%{"name" => name, "path" => path, "sha" => sha, "subpath" => subpath}]` (non-secret metadata, alongside `"checkout"` and `"session"`).
3. **`PodPlug` & Primary Streaming Route (`pod_plug.ex`, `Archeto.Nodes.Checkout`):**
   - Primary exposes `GET /nodes/runs/:run/references/:name` (authenticated by node credential and authorized against `Nodes.Session`'s run `checkout_context.references`, which pins the allowed `(name, sha, subpath)` list). Primary streams `git archive --format=tar.gz <sha> [-- <subpath>]` with a configurable byte cap (e.g. 256 MiB per reference, 512 MiB total).
   - `PodPlug` (`apps/archeto/lib/archeto/node_agent/pod_channel/pod_plug.ex`) adds `GET /reference/:name` under the existing `control` client-cert mTLS guard (bound to the pod's `CN` and IP) and relays via `Upstream`.
4. **Pod Init & Volume Layout (`PodSpec`, `apps/archeto/priv/k8s_pod/seed`):**
   - `seed` init container (`priv/k8s_pod/seed`) mounts the disk-backed `work` `emptyDir` RW at `/arb/work`. For each entry in `manifest.json`'s `"references"`, `seed` calls `fetch_controller "reference/$name"` into `$root/refs/$name` (`/arb/work/refs/<name>`), extracts via `tar -xzf ... --no-same-owner`, and **fails closed** if `find "$dest" ! -type f ! -type d -print -quit` finds any symlink/FIFO/device node (preventing symlink escapes across volumes, matching `/boot` unpacking in `seed:92`).
   - `PodSpec.work_mounts/2` (`pod_spec.ex:963`) adds, for `role == :worker` only:
     ```elixir
     %{"name" => "work", "mountPath" => ref.path, "subPath" => "refs/#{ref.name}", "readOnly" => true}
     ```
     sorted parent-before-child by `sort_mounts/1`.
   - `snapshotter` (`priv/k8s_pod/snapshotter`) **never mounts `refs/`**, so reference repos are excluded from checkpoints and never uploaded back to primary.
   - Because `worker` mounts each `subPath` with `"readOnly": true` (never the root of `work`), Linux VFS / gVisor (`runsc`) enforces `EROFS` on every write attempt inside `ref.path`.
   - **Cleanup:** When `Controller` deletes the pod, kubelet reclaims the `emptyDir` automatically. On remote machine Podman (`NodeAgent.Run`), `NodeAgent` fetches the same `/nodes/runs/:run/references/:name` archive into `<run_dir>/refs/<name>`, mounts it `:ro` in `Container`, and removes it with `<run_dir>`.

### 2.6 Agent Adapter Visibility

Verified against the installed CLIs in this repo:

| Adapter | Flag / Mechanism | Security / Write Rule | Notes |
|---|---|---|---|
| **Claude** (`Archeto.Agents.Claude`, `claude.ex`) | `--add-dir <mount_path>` (repeatable) | `Claude.Security` adds `Edit(//<mount_path>/**)` to `--settings` `deny` | `claude --help` documents `--add-dir <directories...>` for readable/accessible dirs; deny list blocks `Edit`/`Write` on host; OS `:ro`/`readOnly` blocks everywhere in containers/pods |
| **agy / Gemini** (`Archeto.Agents.Gemini`, `gemini.ex`) | `--add-dir <mount_path>` (repeatable) | `Gemini.Security` keeps `read_file(**)` in `:strict` and emits **no** `write_file(<mount_path>)`; `:strict` also jails via `Jail` (`--ro-bind`) or `Container` (`:ro`) | `agy --help` documents `--add-dir` ("Add a directory to the workspace (repeatable)") |
| **Codex** (`Archeto.Agents.Codex`, `codex.ex`) | **Prompt paths only — do NOT pass `--add-dir`** | Under host `:auto`, `sandbox_workspace_write.writable_roots` remains `[<worktree>, <git-common-dir>]` | `codex exec --help` defines `--add-dir <DIR>` as *"Additional directories that should be **writable** alongside the primary"*. Omitting `--add-dir` keeps Codex's `workspace-write` sandbox from opening the mount for writes; reads work via path in prompt, and podman/K8s enforce `:ro` at VFS level |
| **Qwen / Grok** | Prompt paths only | Prompt + OS jail when applicable | No CLI dir flag needed |

---

## 3. Data Model, Epic Inheritance, Migrations & Surface

### 3.1 Schema Additions

All new columns are nullable or default-inert so existing tickets, runs, and rounds are unaffected.

1. **`Archeto.Tasks.Issue` (`apps/archeto/lib/archeto/tasks/issue.ex`):**
   - `reference_repos` (`{:array, :map}`, public, default `[]` or `nil`): list of `%{"repo" => key, "ref" => ref}`. Validated: `repo` non-empty string in workspace `repo_paths` (when workspace loaded), valid git ref (no leading `-`, no `..`, no whitespace/control chars).
   - `story_context` (`:map`, public, nullable): allowed **only when `issue_type == :epic`** (Ash validation rejects on non-epics). Shape: `%{"repo" => key, "ref" => branch, "path" => rel_path}`. Validated: `repo` in workspace `repo_paths`, `ref` valid branch name (and not workspace's default branch), `path` relative non-empty normalized path with no `..` or NUL.
   - `acceptance_checks` (`{:array, :map}`, public, nullable): structured verification instruments authored on the ticket (immutable to `:worker` tokens, which only call `ticket_update_progress`). Keeping `Issue.acceptance` as `:string` preserves compatibility with `ReviewVerification`, `AcceptanceSplit`, `RequireAcceptanceCriteria`, and external tracker sync.
     Item schema:
     ```json
     {
       "id": "chk-1",
       "text": "POST /auth/refresh rotates the token and revokes the old family",
       "verify": {
         "command": "mix test test/auth/refresh_test.exs:42",
         "cwd": "apps/api",
         "expect": {"exit": 0, "contains": null},
         "timeout_s": 120
       },
       "human": false,
       "baseline_red": "optional pre-work failure excerpt"
     }
     ```
     (`verify` and `human: true` are optional; an item may have `verify`, `human: true`, or neither; `verify` + `human: true` together is rejected as contradictory unless explicit manual re-check is intended — simpler to require `not (verify != nil and human == true)`.)
   - `acceptance_checks_path` (`:string`, public, nullable): optional repo-relative path to an in-worktree JSON checks file holding the same item array schema (or `{"checks": [...]}`). Validated relative, no `..`, `.json` or plain path. **Named `acceptance_checks_path` (CLI `--acceptance-checks`), NOT `acceptance_file`**, because `ArchetoCli.AcceptanceFlags` (`apps/archeto_cli/lib/archeto_cli/acceptance_flags.ex:15`) already owns `--acceptance-file` for reading markdown acceptance text from a local file at `arb ticket create`/`update`.
   - `acceptance_append_only` (`:boolean`, public, default `false`): when `true` and `acceptance_checks_path` is set, enables the base-vs-head append-only check in `ReviewGate`.

   *`RequireAcceptanceCriteria` integration:* A ticket with non-empty `acceptance_checks` or `acceptance_checks_path` satisfies the acceptance-criteria promotion gate (`acceptance_waived` not required) even if markdown `acceptance` is blank.

2. **`Archeto.Workers.Run` (`apps/archeto/lib/archeto/workers/run.ex`):**
   - `reference_refs` (`{:array, :map}`, nullable): `[%{"repo" => ..., "ref" => ..., "sha" => ..., "subpath" => ..., "source" => ...}]`. Recorded at dispatch and on reviewer/fix runs.

3. **`Archeto.ReviewGate.Round` (`apps/archeto/lib/archeto/review_gate/round.ex`):**
   - `check_results` (`{:array, :map}`, nullable): `[%{"id" => ..., "text" => ..., "kind" => "verify" | "human" | "append_only", "status" => "pass" | "fail" | "timeout" | "error" | "human_pending", "exit_code" => int | nil, "duration_ms" => int | nil, "output_excerpt" => string | nil}]` (excerpt capped at 2 KiB per item).

### 3.2 Epic Inheritance

Resolution happens **dynamically at read/dispatch/review time** by walking `:parent_of` ancestors (`Issue.parents_of/1`, `issue.ex:2541`) rather than copying onto children at creation time, so updating an epic's `story_context` ref or `reference_repos` takes effect immediately for every open child:

- **`story_context`:** Nearest `:epic` ancestor with non-nil `story_context`. If a child has multiple `:parent_of` epics carrying distinct non-nil `story_context`s, dispatch refuses (`{:error, {:ambiguous_story_context, epic_ids}}`) rather than guessing.
- **`reference_repos`:** Ancestor epic `reference_repos` merged with child `reference_repos`; if the child names the same `repo` key, the child's entry overrides the epic's.
- **`ticket_show`:** Exposes computed `effective_reference_repos` and `effective_story_context` alongside the ticket's own fields so coordinators and operators see what dispatch will mount.

### 3.3 Workspace Config Additions (`Archeto.Tasks.Workspace.ConfigSchema`)

All optional, defaulting to today's behavior when omitted:

- `review.acceptance_verify_timeout_s` (integer, default `120`, max `600`)
- `review.acceptance_verify_budget_s` (integer, default `900` per round)
- `review.acceptance_append_only` (boolean, default `false` — workspace-wide opt-in)
- `review.trust_branch_verify_commands` (boolean, default `false` — see §7 Security)
- `review.short_circuit_failed_verify` (boolean, default `true`)

### 3.4 Migrations (`apps/archeto/priv/repo/migrations_common/`)

Written in portable Ecto DSL only (no raw SQL, matching `20261217071206_backfill_archeto_module_names.exs` where `:map` / `{:array, :map}` round-trip cleanly on both SQLite JSON text and Postgres `jsonb`):

1. Migration 1 (Ticket A1): `alter table(:issues)` add `:reference_repos, {:array, :map}`, `:story_context, :map`; `alter table(:worker_runs)` add `:reference_refs, {:array, :map}`.
2. Migration 2 (Ticket B1): `alter table(:issues)` add `:acceptance_checks, {:array, :map}`, `:acceptance_checks_path, :text`, `:acceptance_append_only, :boolean, default: false, null: false`; `alter table(:review_gate_rounds)` add `:check_results, {:array, :map}`.

### 3.5 MCP / CLI / REST Surface (Parity)

- **MCP (`Catalog`, `Tools.Task`, `RefinePolicy`):**
  - `ticket_create` / `ticket_update`: accept `reference_repos`, `story_context` (epics only), `acceptance_checks`, `acceptance_checks_path`, `acceptance_append_only`. Workers cannot call these; `:refine` and `:epic_pair` may set `acceptance_*` / `reference_repos` inside their subtree, but **cannot mutate `story_context`** on the bound epic (coordinator/operator only).
  - `ticket_show`: returns raw + `effective_reference_repos`, `effective_story_context`.
  - `worker_show` / `worker_runs`: include `reference_refs`.
  - `review_gate_rounds_list`: includes `check_results`.
  - `pair_open`: accepts an epic ID (requires `story_context` on that epic).
- **REST (`IssueController`, `WorkerController`, `ReviewGateRoundController`, `IssueSerializer`):** expose the same JSON fields; `POST /api/issues/:id/pair` supports epics.
- **CLI (`ArchetoCli`):**
  - `arb ticket create` / `arb ticket update`: `--ref-repo <repo>@<ref>` (repeatable), `--story-context <repo>:<ref>:<path>`, `--acceptance-checks <path>`, `--acceptance-append-only` / `--no-acceptance-append-only`.
  - `arb ticket show`, `arb worker show`, `arb review rounds`, `arb pair <epic-id>` display/invoke the new fields cleanly.

---

## 4. ReviewGate: Reviewer Mounts, Instruments, Human Items, Append-Only & Verdict Guard (`#1790`)

### 4.1 Reviewer parity on reference mounts

`ReviewGate` (`apps/archeto/lib/archeto/worker/review_gate.ex`) loads `reference_refs` from the authoring `Run` (or resolves once when `complete_without_author` has no run `reference_refs`, storing them on `review_gate_state` and the reviewer's `Run`). Every reviewer round and every `:impl` fix round receives the **same pinned SHAs** through the exact same `ReferenceMounts` pipeline (`Jail` / `Container` / `PodSpec`). `review_prompt/1` (`review_gate.ex:10250`) and `PromptBuilder.review_prompt/2` (`prompt_builder.ex:1217`) render the mount paths and SHAs (and the `story_context` read-first notice when present).

### 4.2 Running `verify` instruments (`Archeto.Worker.AcceptanceChecks`)

Before spawning the LLM reviewer on Round 1 (`launch_first_reviewer_in_checkout/1`) and on every subsequent round (`dispatch_next_review/2`), `ReviewGate` evaluates all instruments attached to the ticket (`Issue.acceptance_checks` plus parsed items from `Issue.acceptance_checks_path` in the checkout at `head_sha`):

1. **Append-only check (if enabled):**
   - Compare `origin/<target_branch>:<acceptance_checks_path>` against `<head_sha>:<acceptance_checks_path>`.
   - If the file existed at `origin/<target_branch>`, every prior item (keyed by `id`) must still exist at `<head_sha>` with identical `text`, `verify`, and `human` values. Deleting, rewording, or weakening an existing item records a blocking `append_only` failure in `check_results` naming the modified/deleted IDs. Adding new items at the end is allowed.
   - Any `"passes"` / `"status"` boolean stored inside the repo file is **ignored**; only live execution determines status.

2. **Execution environment & placement:**
   - **Host / local podman:** Executed via the same sandbox runner pattern `Archeto.Worker.TestRun` (`test_run.ex`) uses — `Jail.wrap` (`worktree_readonly: true`, `worktree_scratch` for `_build`/`deps`, `network: false` / `--unshare-net`) or `ContainerSpawn.run_side_command` (`--network=none`). `cwd` is resolved inside the worktree (`Path.expand(cwd, worktree)` verified to remain strictly inside `worktree`).
   - **Cluster-only (`mesaana`, `Backend.K8s`):** `Backend.K8s` deliberately has no `pods/exec` (`k8s.ex:62`). When placement has no local sandbox on primary (i.e. `Placement` selects a cluster node / primary is in `pod_mode` without local podman/bwrap), `AcceptanceChecks` dispatches a **credential-less command-only verification pod** via `NodeAgent` (`network: "none"`, repo's run image + `seed_layer` + `test_services`, `command: ["sh", "-c", <runner_script>]`, `checkout` at `head_sha`, **no** LLM CLI, **no** API credentials, **no** git credentials, **no** MCP token). Output streams via `ARB_EVENTS` and exits with the runner's structured result.
   - **Timeouts, network, cost:** Per-item timeout (`verify.timeout_s` or `review.acceptance_verify_timeout_s`, default 120s) + per-round cap (`review.acceptance_verify_budget_s`, default 900s). Network is off (`--network=none` / `--unshare-net`) except loopback `test_services`. LLM cost is `$0`.

3. **Short-circuit & red→green round tracking:**
   - Every round writes `check_results` to `Archeto.ReviewGate.Round`.
   - If `append_only` failed or any `verify` check returned `fail` / `timeout` / `error`:
     - Under `review.short_circuit_failed_verify: true` (default), `ReviewGate` records the round (`verdict: :request_changes` with structured failure findings quoting the exact command, `cwd`, exit code, and bounded output tail) and routes directly to the implementer revise pass **without spending LLM reviewer quota**.
     - When all `verify` items pass (`status: "pass"`), `ReviewGate` spawns the LLM reviewer and injects a **"Verified Acceptance Instruments (already executed at `<head_sha>`)"** table into `review_prompt/1`, showing each item's `pass` status and any `red -> green` transitions from the prior round, and instructing the reviewer not to re-run those commands or mark `VERIFICATION: PARTIAL` for them.

### 4.3 `human: true` acceptance items

- During `ReviewGate`: `human: true` items are recorded in `check_results` with `status: "human_pending"` (`kind: "human"`). The reviewer prompt instructs the reviewer to mark them `[HUMAN]` (or `[DEFERRED]`) in `CRITERIA:` and **not** to block `APPROVE` or declare `VERIFICATION: PARTIAL` on their account.
- **Parser integration (`Archeto.Worker.ReviewVerification`, `review_verification.ex:19`):** Add `[HUMAN]` to `@criteria_line` (`MET | NOT MET | N/A | DEFERRED | HUMAN`) so `criteria_present?/1` counts them while `unmet_criteria?/1` (`@criteria_unmet`) does **not** treat `[HUMAN]` as `[NOT MET]`.
- **Surfacing as an attention item:** When ReviewGate approves a ticket that has `human: true` items (in either `acceptance_checks` or `acceptance_checks_path`), the ticket enters `:merging` with PR opened (or post-ReviewGate direct merge) and **raises `attention_cause: :awaiting_human_acceptance`** (`owner: :operator`, `waiting_on: :human_verification`, detail listing the `human: true` items) and sets `auto_merge: false` for that PR so Watchdog holds merge until the operator resolves it (`arb ticket verify` / UI action clearing the attention and enabling merge). *(See §8 Open Question 3 for pre-merge vs. post-merge `:verifying` timing.)*

### 4.4 Interaction with the Verdict Guard (`bd-wnmi62` / `#1601` `[VERIFIED]`)

`bd-wnmi62` fixes `:unaddressed_findings` (`ReviewFindings.approval_gap/3`, `review_findings.ex` + `review_gate.ex:4638`) so a reviewer's verification-only prose finding can be resolved via `[VERIFIED]` + `VERIFICATION: FULL` without touching a file. Command-verified acceptance (`#1790`) composes cleanly with that guard and never triggers `verdict_guard_exhausted`:

1. **Deterministic checks bypass prose `DISPOSITIONS`:** Failed `verify` checks live in `Round.check_results` (`kind: "verify"`), not as un-tracked prose findings. On the next round, `AcceptanceChecks` **re-runs the instrument itself** at the new `head_sha`. If it passes (`fail -> pass`), the item is green by direct machine observation — no `[ADDRESSED]` / touched-file heuristic (`ReviewFindings.unproven?/3`) is ever consulted.
2. **Authoritative `CRITERIA` enforcement:** In `ReviewGate.dispatch_verdict/2`, if any `verify` or `append_only` item in the current head's `check_results` is non-passing, an `APPROVE` is rejected deterministically before `finalize_approval/3` (even if the LLM reviewer erroneously claimed `[MET]`).
3. **No false `PARTIAL`:** If the reviewer notes it did not re-run commands already verified by `AcceptanceChecks`, `ReviewVerification` treats pre-verified instruments identically to `ReviewCi`'s green CI exemption (`partial_only_full_suite?/1`, `review_verification.ex:55`).

---

## 5. Attention & Coordinator Flow: "Story Context Update Due" (`#1789`)

### 5.1 Lifecycle (`EscalationKind`, `Attention`, `CoordinatorNotifier`)

1. **New escalation kind & attention cause:**
   - Add `:story_context_update_due` to `Archeto.Messages.EscalationKind` (`apps/archeto/lib/archeto/messages/escalation_kind.ex`, scope `:ticket`) and `Archeto.Tasks.Lifecycle.Attention.causes/0` (`apps/archeto/lib/archeto/tasks/lifecycle/attention.ex:176`), mapped to `owner: :coordinator`, `waiting_on: :story_context_update`.
   - Extend `Attention.of/2` (`attention.ex:183`) so an `:epic` (`issue_type == :epic`) in `:backlog`, `:queued`, or `:active` renders a stored `:story_context_update_due` cause (today `Attention.of/2` drops attention for `:backlog` and `:queued`, which would hide updates on epics whose children are being worked while the epic sits in `Ready`/`Backlog`).

2. **When it fires:**
   - Primary hook: Inside `Archeto.Tasks.Verification.finalize_merged/2` (covering both `MergeQueue` and `MergedPRFinalizer` when a child lands on `:verifying` or `:closed`) and `Issue.maybe_auto_close_parents/1` (`issue.ex:2468`) on `:close` (covering direct/manual closes, guarded by a per-transition flag or dedup so `:verifying -> :closed` updates rather than duplicating, and skipping `wont_fix`/`duplicate` closes if desired — or noting the close reason).
   - For each `:parent_of` epic ancestor with `story_context != nil` (and not `:closed`): post `:story_context_update_due` on the **epic** (`CoordinatorNotifier.story_context_update_due/2`), naming the landed child's `id`, `title`, `pr_ref`, and `story_context` `{repo, ref, path}`.
   - *(Optional scope/order trigger — see §8 Open Question 6.)*

3. **Deduplication:**
   - `Escalation.post/1` deduplicates `:ticket`-scoped escalations by `{escalation_kind, task_ref}` (`{:story_context_update_due, epic.id}`).
   - When a second or third child lands before the coordinator handles the first item, **no second escalation or attention item is created**. Instead, `Escalation.post/1` appends the new child bullet to the open escalation's body and updates `epic.attention_detail` (`"Story context update due — 3 children landed: bd-a (#10), bd-b (#11), bd-c (#12)"`), keeping the original `attention_since`.

4. **Clearing:**
   - Cleared explicitly when the coordinator handles it via `coordinator_inbox_clear` (with `task_id: epic.id` / `escalation_id`) or `Attention.clear/2` (`arb attention clear <epic>`), **or** automatically when an epic pair session (`#1791`) completes `pair_done` after pushing commits to `story_context.ref`.
   - Child state transitions never clear the epic's `:story_context_update_due` attention; closing the epic itself resolves it.

---

## 6. Epic Pair Sessions (`#1791`)

### 6.1 Opening (`Archeto.Sessions.Pair.open/2`)

`Archeto.Sessions.Pair.open/2` (`apps/archeto/lib/archeto/sessions/pair.ex:155`) detects `issue.issue_type == :epic` and routes to `open_epic/2`:

1. **Preconditions:**
   - `issue.story_context` must be non-nil (`{:error, :epic_missing_story_context}` otherwise).
   - `story_context.repo` must resolve in `repo_paths`.
   - **Protected-branch check at open:** `story_context.ref` must **not** match the repo's default branch (`origin/HEAD` / `RepoConfig` default branch) or configured protected branch rules; if it does, refuse immediately (`{:error, {:protected_story_branch, ref}}`).
   - Enforce single live session per epic via `sessions_live_issue_binding_index` (reopen if a live `:pair` session already exists; refuse if a `:refine` session is live).
2. **Worktree & Reference Mounts:**
   - Provision a dedicated worktree on `story_context.repo` checked out on `story_context.ref` (`<worktree_root>/story-<epic_id>-<sanitized_ref>`), fetching `origin/<ref>` first (or cutting from `origin/<default_branch>` only if explicitly created? Safer: require `origin/<ref>` or local `<ref>` to exist, refusing typo'd branch names!).
   - Materialize read-only reference mounts beside it (`<worktree_root>/_refs/pair-<session_id>/...`): using `epic.reference_repos` if non-empty, else all other `repo_paths` repos in the workspace at `origin/<default_branch>` (excluding `story_context.repo` when on the same ref).
   - Pair sessions run on the host via `Sessions.Provisioning` (`apps/archeto/lib/archeto/sessions/provisioning.ex`) and `Sessions.Runner.Host` (Claude Code or agy), receiving `--add-dir` for each reference mount plus `Edit(//<mount_path>/**)` denies in `Claude.Security` and `0444`/`0555` file permissions.

### 6.2 Token Scope (`:epic_pair` tier)

Add an `:epic_pair` tier (or policy profile) to `Archeto.MCP.Scope` (`apps/archeto/lib/archeto/mcp/scope.ex`) and `Archeto.MCP.RefinePolicy` (`apps/archeto/lib/archeto/mcp/refine_policy.ex`):

- **Claims:** `tier: :epic_pair`, `workspace_id`, `issue_id: epic.id`, `session_id` (revocable on session kill/end/done via `check_revocation/1`), `can_dispatch: false` (hard-wired off).
- **Read tools:** Same workspace-scoped read set as `:refine` (`ticket_show`, `ticket_list`, `ticket_ready`, `dep_list`, `repo_list`, `skill_list`, `workspace_show`, etc.).
- **Write tools:**
  - `ticket_create`: **must** carry `parent_id` inside the bound epic's `parent_of` subtree (cannot file unparented top-level tickets outside the epic).
  - `ticket_update`, `ticket_update_progress`, `dep_add`, `dep_remove`: doubly gated by `Tools.authorize_subtree/2` and `Tools.authorize_subtree_edge/4` (`apps/archeto/lib/archeto/mcp/tools.ex:1289-1370`), **plus** an explicit guard denying updates to `story_context` or `reference_repos` on the epic from `:epic_pair`.
  - `ticket_promote`: allowed inside subtree (matching `:refine` — see §8 Open Question 5).
  - `pair_done`: allowed **only** for the bound `epic.id`.
- **Denied tools:** `worker_dispatch`, `worker_resume`, `worker_review`, `ticket_close`, `ticket_verify`, `ticket_demote`, `ticket_rank`, `pair_open`, `pair_end`, `workspace_config_*`, `ticket_create_batch`, mail/alert/breaker tools. `RefinePolicyTest` continues to assert every `Catalog` tool has an explicit decision.

### 6.3 Push Identity, Protected-Branch Refusal & Credential/Egress Alignment (`bd-dx02fk`)

This aligns directly with the credential-less-workers direction in `bd-dx02fk` (#1379) and the existing server-push architecture (`bd-bsmkfu`, `Archeto.Worker.HostCredential`):

1. **Inside the interactive session (zero push capability):**
   - `Archeto.Sessions.PairGuard` (`apps/archeto/lib/archeto/sessions/pair_guard.ex`) installs a `pre-push` hook via `GIT_CONFIG_*` `core.hooksPath` that **refuses all `git push`** inside an epic pair session (`"commit locally; run Done (pair_done) to push the story branch"`), and `Claude.Security` / `PairGuard.bypass_rules/0` deny `git push`, `gh pr create`, `glab mr create`, `--no-verify`, and `core.hooksPath` overrides.
   - No forge push token is injected into the session's environment.
2. **At `Done` (`Archeto.Sessions.Pair.finish/2` on the Archeto server):**
   - **Clean-state check:** Worktree must be on `story_context.ref` with **no uncommitted changes**.
   - **Zero-commit handling:** If `0` commits ahead of `origin/<story_context.ref>` (e.g. the pair only filed/ordered child tickets and did not edit the planning folder), `Done` succeeds cleanly (`route: :no_changes`) without failing `:no_commits`.
   - **Injected-config check:** `Worktree.has_injected_config_in_commits?/2` refuses `.mcp.json` or agent config in commits.
   - **Folder confinement check:** Verify every path touched in `origin/<ref>..HEAD` lies under `story_context.path` (`git diff --name-only`). Commits touching files outside `story_context.path` are refused (`{:error, {:outside_story_context_path, files}}`), because epic `Done` bypasses ReviewGate and PR review.
   - **Protected-branch refusal:** Re-check both local default-branch config and forge branch protection via `HostCredential.forge_token/3` (GitHub branch protection API / GitLab protected branches API) before pushing; refuse on protected branch (`{:error, {:protected_branch, ref}}`).
   - **Server-side push:** Rebase cleanly onto `origin/<ref>` (`reconcile_before_push`, **never** `--force` or `--force-with-lease`), then push using `Archeto.Worker.HostCredential.for_repo/3` (`apps/archeto/lib/archeto/worker/host_credential.ex:67`) — the same scoped `github_app` / `gitlab_project_token` / `deploy_key` / `token` path `Worker.push_for_hosted_pr/3` uses (`worker.ex:11806`). Skip `PrepushCheck`, skip `ReviewGate`, open no PR.
   - **Post-push:** Clear any open `:story_context_update_due` attention/escalation on the epic, record an audit `Run` (`kind: :implement`, `role: "epic_pair"`), and end the session (revoking the `:epic_pair` token).

---

## 7. Security & Threat Model

| Surface | Threat | Mitigation & Layer | Accepted Residual / Gap |
|---|---|---|---|
| **Reference mounts (`#1788`, `#1789`, `#1791`)** | Worker modifies reference repo / planning folder to poison other tickets or host checkout | Host `0444`/`0555` `git archive` (no `.git` dir); bwrap `--ro-bind` last; Podman `:ro`; K8s `PodSpec` `subPath` `"readOnly": true` (VFS `EROFS`); `Claude.Security` `Edit(//...)` deny | Unjailed host Claude / Codex `:bypass` can `chmod` same-UID host files (`docs/worker-security.md`); mitigated by running workers under `podman`/K8s or `bwrap` |
| **Pod / Node tar extraction (`#1788` A2)** | Malicious repo tree with symlinks escaping mount path or special files in `git archive` | `tar --no-same-owner` + fail-closed `find ! -type f ! -type d` check in `priv/k8s_pod/seed` and host/node extractors; `snapshotter` never mounts `refs/` | Archive byte cap (256 MiB/mount, 512 MiB total) prevents `work` `emptyDir` exhaustion |
| **Command-verified acceptance (`#1790`)** | Worker weakens `verify.command` or falsifies pass status in `acceptance_checks_path` | Server-side `Issue.acceptance_checks` is unwritable by workers; in-repo `acceptance_checks_path` protected by base-vs-head append-only diff check; embedded status fields ignored | If `trust_branch_verify_commands: false` (default for untrusted branches), branch-added commands require operator review or run only inside `--network=none` credential-less sandbox |
| **Untrusted `verify.command` execution (`#1790`)** | Malicious command exfiltrates secrets or mutates host/forge | Runs in `Jail` (`worktree_readonly: true`, `--unshare-net`), local `Container` (`--network=none`), or credential-less K8s command pod (`network: "none"`, zero LLM/git/MCP secrets) | None on podman/K8s/bwrap; host fallback refuses if sandbox unavailable when policy requires confinement |
| **Epic pair token (`#1791`)** | Session files tickets outside epic, reparents unrelated backlog, mutates `story_context`, or dispatches workers | `:epic_pair` tier with `can_dispatch: false`, `authorize_subtree`/`authorize_subtree_edge`, `ticket_create` requires `parent_id` in subtree, `story_context` edits denied, `session_id` revocation on close | Same-workspace read access is deliberately broad (matching `:refine`) |
| **Epic pair direct push (`#1791`)** | Session pushes to `main`, pushes code edits without PR, or leaks forge credentials | Session holds no push credential (`PairGuard` blocks `git push`); server pushes via `HostCredential.for_repo/3`; refuses default/protected branches, refuses `--force`, refuses commits touching outside `story_context.path` | Requires `HostCredential` (`git_credentials`) configured on repo; falls back to operator credential only if workspace opts into `legacy_operator` |

---

## 8. Recommended Cut, Ordering & Dispositions

### 8.1 Recommendation: New Parent Epic + 6 Ordered Children (Two Parallel Tracks)

Do **not** implement `#1788`–`#1791` as one monolithic PR (that would span schemas, `Dispatch`, `Jail`, `Container`, `RunSpec`, `BootBundle`, `PodPlug`, `PodSpec`, 3+ agent adapters, `ReviewGate`, `Attention`, `Sessions.Pair`, and `MCP.Scope` in one D5-sized diff).

Instead, group the work under **one new parent epic** (`auto_close: true`, `P2`) with **6 ordered children** across two independent tracks:

- **Track A (Reference Mounts -> Story Context -> Epic Pair):** `A1 -> A2 -> A3 -> A4`
- **Track B (Command-Verified Acceptance, parallel with Track A):** `B1 -> B2`

Splitting K8s/remote `RunSpec` support (`A2`) from local/core `ReferenceMounts` (`A1`), and splitting `human: true` attention handling (`B2`) from automated `ReviewGate` command execution (`B1`), eliminates every D4 ticket in the backlog and yields six focused, testable D2–D3 PRs.

### 8.2 Disposition of Existing Tickets

| Existing Ticket | GitHub | Disposition | Reason |
|---|---|---|---|
| `bd-6hu632` | `#1788` | **Rewrite & keep as Ticket A1** (move under new epic) | Keep core `ReferenceMounts` + data model + local `Jail`/`Container` + adapters + `ReviewGate` SHA parity (`D3`); move remote/K8s cluster pod plumbing (`BootBundle`/`PodPlug`/`PodSpec`/`seed`) to `A2` so neither PR is D4 |
| `bd-2jtoqw` | `#1789` | **Rewrite & keep as Ticket A3** (move under new epic; drop D4→D3; blocked by `A1`, `A2`) | Reuses `A1`+`A2` mounts; drops optional worker-proposed `where_it_stands.md` artifact (see §8.3) |
| `bd-mag0uy` | `#1790` | **Rewrite & keep as Ticket B1** (move under new epic; remains D3, independent of Track A) | Rename CLI flag `--acceptance-file` → `--acceptance-checks` (collision with `ArchetoCli.AcceptanceFlags`); separate server-owned `acceptance_checks` from repo `acceptance_checks_path`; split `human: true` attention flow into `B2` |
| `bd-3u5jb2` | `#1791` | **Keep & update as Ticket A4** (move under new epic; remains D3; blocked by `A3`) | Clarify `:epic_pair` MCP tier, `PairGuard` blocking in-session `git push`, server-side `HostCredential` push, protected-branch & `story_context.path` checks, and zero-commit clean `Done` |

### 8.3 What We Recommend NOT Building (and Why)

1. **Worker-proposed replacement `where_it_stands.md` artifacts (`#1789` optional item 4):** Assumes a specific planning filename and whole-file replacement convention, violating §1 goal #3 (methodology-neutral). Workers already report discoveries and state changes in `notes` and PR descriptions, which the coordinator synthesizes when resolving `"story context update due"`.
2. **Full git clones (`PrivateClone` / linked worktrees) for reference mounts:** Unnecessary `.git` guard/alternates complexity across sandboxes and impossible to mount cleanly on cluster pods without extra bundle/store plumbing; `git archive` snapshots are `.git`-free, support `subpath`, and work uniformly everywhere.
3. **Containerized / cluster-pod interactive `pair_open` sessions:** `Archeto.Sessions.Pair` runs interactive host sessions (`tmux` + `Provisioning`). Containerizing interactive pair sessions is separate infrastructure not needed for `#1791`.
4. **Trusting pass/fail status booleans inside an in-repo JSON file:** `ReviewGate` evaluates `verify` commands live and treats any status field in `acceptance_checks_path` as untrusted metadata.

### 8.4 Proposed Ticket List

#### Parent Epic (New)
- **Title:** `Story-level planning support: reference mounts, epic story context, command-verified acceptance, epic pair sessions`
- **Type:** `epic` · **Priority:** `P2` · **auto_close:** `true`

#### Ticket A1 (`bd-6hu632` rewritten · `feature` · `P2` · `D3`)
- **Justification:** D3 — cross-cutting across `Issue`/`Run` migrations, `Dispatch` ref pinning, `Jail`/`Container` read-only mounts, 3 agent adapters, and `ReviewGate` SHA parity.
- **Dependencies:** None (unblocked).
- **Acceptance:**
  - [ ] Migration adds `issues.reference_repos` and `worker_runs.reference_refs`; `ticket_create`/`ticket_update`/`ticket_show`, REST, and `arb ticket` expose `reference_repos` (including `effective_reference_repos`), refusing unknown `repo_paths` keys or unresolved refs at dispatch.
  - [ ] `Archeto.Worker.ReferenceMounts` fetches and pins `{repo, ref}` to immutable commit SHAs at dispatch, records `reference_refs` on `Run`, and materializes `0444`/`0555` `git archive` trees under `<worktree_root>/_refs/<scope_id>/` (cleaned up on teardown + `WorktreeSweeper`).
  - [ ] Host/bwrap (`Jail`) and local Podman (`ContainerSpawn`) bind mounts read-only; `Claude` and `Gemini` (agy) pass `--add-dir` (plus `Claude.Security` `Edit(//...)` denies), `Codex` omits `--add-dir` and receives paths in prompt; `ReviewGate` reviewers and fix rounds receive the exact `Run` SHAs.
  - [ ] Remote/cluster placement (`NodeAgent`) refuses cleanly with a typed error until Ticket A2 lands rather than silently dropping reference mounts.

#### Ticket A2 (New · `feature` · `P2` · `D3`)
- **Justification:** D3 — spans `RunSpec` allowlist, mTLS `PodPlug` tar streaming, `PodSpec` `readOnly` `subPath` mounts, and `priv/k8s_pod/seed` shell unpacking with symlink/size security checks.
- **Dependencies:** Blocked by A1.
- **Acceptance:**
  - [ ] `RunSpec` adds `"reference"` mount kind; `ContainerSpawn.remote_spec/3` and `BootBundle` include non-secret `"references"` metadata.
  - [ ] Primary serves `GET /nodes/runs/:run/references/:name` (`git archive` tar.gz) authorized against run context; `PodPlug` exposes `GET /reference/:name` over mTLS `control` cert.
  - [ ] `priv/k8s_pod/seed` unpacks each reference under `work` `refs/<name>` and fails closed on symlinks/non-regular files; `PodSpec` mounts each `subPath` with `"readOnly": true` on `worker` only (`snapshotter` excludes `refs/`); remote Podman `NodeAgent.Run` mounts `:ro`.
  - [ ] Cluster-pod (`PodSpec` + `BootBundle` + `PodPlug`) and `RunSpec` tests verify `EROFS` write enforcement and cleanup.

#### Ticket A3 (`bd-2jtoqw` rewritten · `feature` · `P2` · `D3`)
- **Justification:** D3 — epic inheritance with ambiguity refusal, `Attention` rendering on non-closed epics, `EscalationKind` deduplication across multiple landed children, and `MergedPRFinalizer`/close hooks.
- **Dependencies:** Blocked by A1, A2.
- **Acceptance:**
  - [ ] `Issue.story_context` (`{repo, ref, path}`) validated on `:epic` issues only; children dynamically inherit `story_context` and `reference_repos` at dispatch/review (ambiguous multi-epic `story_context` refused).
  - [ ] Child dispatch and `ReviewGate` mount `story_context` via `ReferenceMounts` (`subpath: path`) at the ref's current SHA (reused by reviewer) and instruct the agent to read the folder in full first.
  - [ ] Child landing (`:verifying` / `:closed`) raises `:story_context_update_due` on the parent epic; `Escalation.post/1` deduplicates repeated child merges into one item citing all landed children; `Attention.of/2` surfaces it for non-closed epics and clears on coordinator clear.
  - [ ] Epics and workspaces without `story_context` behave identically to today.

#### Ticket A4 (`bd-3u5jb2` kept/updated · `feature` · `P2` · `D3`)
- **Justification:** D3 — security-sensitive `:epic_pair` MCP scope, `PairGuard` push blocking, server-side `HostCredential` push, forge protected-branch refusal, and `story_context.path` commit confinement.
- **Dependencies:** Blocked by A3.
- **Acceptance:**
  - [ ] `Sessions.Pair.open/2` on an epic without `story_context` or targeting a default/protected branch refuses with a clear error; on a valid epic, opens a host pair session on `story_context.ref` with workspace/epic code repos mounted read-only via `ReferenceMounts`.
  - [ ] `:epic_pair` scope tier in `Scope` + `RefinePolicy` allows creating/ordering children only inside the epic's `parent_of` subtree (`can_dispatch: false`, no `story_context` mutation, `session_id` revocation) and `pair_done` for the epic.
  - [ ] `PairGuard` blocks in-session `git push` and PR creation; `Pair.finish/2` verifies clean tree, protected-branch refusal (local + forge API), `story_context.path`-only commits, pushes via `HostCredential.for_repo/3` with no PR/ReviewGate, handles 0-commit sessions cleanly, and clears `:story_context_update_due`.

#### Ticket B1 (`bd-mag0uy` rewritten · `feature` · `P2` · `D3`)
- **Justification:** D3 — modifies `ReviewGate` verdict pipeline and `Round` persistence, adds sandboxed/cluster command execution for `verify` instruments, append-only diff enforcement, and verdict-guard integration alongside `#1601`.
- **Dependencies:** Independent of Track A (note integration seam with `#1601` / `bd-wnmi62`).
- **Acceptance:**
  - [ ] Migration adds `issues.acceptance_checks`, `issues.acceptance_checks_path`, `issues.acceptance_append_only`, and `review_gate_rounds.check_results`; CLI uses `--acceptance-checks` (leaving `--acceptance-file` untouched).
  - [ ] `ReviewGate` runs `verify` instruments in the reviewed worktree at `head_sha` inside a network-off, credential-less sandbox (local `Jail`/`Container` or credential-less K8s command pod on `cluster_only`), records `check_results` per round, and short-circuits/blocks `APPROVE` on failure with quoted output.
  - [ ] Re-review rounds re-run instruments directly, display `fail -> pass` transitions, and never trigger `:unaddressed_findings` (`verdict_guard_exhausted`) or false `VERIFICATION: PARTIAL`.
  - [ ] With append-only enabled, modifying or deleting existing items in `acceptance_checks_path` relative to `origin/<target>` fails the check; plain-text acceptance tickets behave identically to today.

#### Ticket B2 (New · `feature` · `P2` · `D2`)
- **Justification:** D2 — localized extension to `ReviewVerification` (`[HUMAN]` criteria token), `Attention`, and `Verification`/`Watchdog` pre-merge hold without touching sandbox or pod layers.
- **Dependencies:** Blocked by B1.
- **Acceptance:**
  - [ ] `ReviewVerification` recognizes `[HUMAN]` criteria status so `human: true` items do not trigger `:unmet_criteria` or `VERIFICATION: PARTIAL` in `ReviewGate`.
  - [ ] Approving a ticket with `human: true` items raises `:awaiting_human_acceptance` (owner `:operator`, waiting_on `:human_verification`) and holds merge (`auto_merge: false`) until resolved via `ticket_verify` / UI.
  - [ ] Tickets without `human: true` items behave identically to today.

---

## 9. Open Operator Questions (Decisions Needed Before Implementation)

These are **not** settled by this design and require an operator choice before or during implementation of the affected ticket:

1. **`AcceptanceChecks` on `cluster_only` workspaces (Ticket B1):** When `worker.placement` is `cluster_only` and primary runs in `pod_mode` without local `podman`/`bwrap`, confirm that dispatching a credential-less, `--network=none` verification pod on `mesaana` is acceptable despite the ~10–30s pod startup latency (alternative: run lightweight commands on primary only when a local repo checkout exists, failing back to cluster pod otherwise).
2. **Untrusted branch-added `verify` commands in `acceptance_checks_path` (Ticket B1):** When a branch *adds* new items to `acceptance_checks_path` that did not exist on `origin/<target>`, should `ReviewGate` execute those branch-added `verify.command`s inside the `--network=none` sandbox (default `review.trust_branch_verify_commands: false` vs `true`)?
3. **`human: true` acceptance gating point (Ticket B2):** Should `human: true` items hold merge pre-merge (`:merging` with `:awaiting_human_acceptance`, recommended) or park post-merge (`:verifying`, matching `verify_after_deploy`)?
4. **Epic `pair_open` default reference repos (Ticket A4):** When `epic.reference_repos` is empty, should `pair_open` automatically mount all other `repo_paths` repos in the workspace at `origin/<default_branch>` (recommended), or require explicit `epic.reference_repos`?
5. **`ticket_promote` inside `:epic_pair` (Ticket A4):** Should `:epic_pair` allow `ticket_promote` inside the epic's subtree (matching `:refine`, convenient during interactive planning with the operator), or restrict children to Backlog until the coordinator/operator promotes them?
6. **Additional triggers for `"story context update due"` (Ticket A3):** Should the attention item fire strictly when a child merges/closes (recommended for low noise), or also when child dependencies/scope are edited?
